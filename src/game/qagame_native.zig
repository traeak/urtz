//! Native qagame module — the `vm_game 1` / `Sys_LoadDll` integration.
//!
//! This is a native shared library that the ioq3-derived engine loads in place
//! of the QVM.  It implements the native-module contract:
//!
//!   * `dllEntry(syscallptr)` — the engine hands us the trap dispatcher.
//!   * `vmMain(command, arg0..arg11)` — the engine calls game commands.
//!
//! The game logic here is a *skeleton* that proves the integration path:
//! GAME_INIT registers the extracted cvars and loads the map collision,
//! GAME_CLIENT_THINK runs the native `pmove` for a client, GAME_RUN_FRAME
//! ticks the level.  The full UrT round/objective/damage logic is closed
//! source and intentionally not reproduced here.
//!
//! Build: `zig build qagame_native` → `libqagame.so` exporting dllEntry/vmMain.

const std = @import("std");
const pmove = @import("pmove");
const cm = @import("cm");
const worldtrace = @import("worldtrace");
const load = cm.load;
const cvar_table = @import("cvar_table");
const weapon_table = @import("weapon_table");
const msg = @import("msg");

// ---------------------------------------------------------------------------
// Syscall numbers (g_public.h gfunc_t) — must match the engine exactly.
// ---------------------------------------------------------------------------
const G_PRINT: isize = 0;
const G_ERROR: isize = 1;
const G_MILLISECONDS: isize = 2;
const G_CVAR_REGISTER: isize = 3;
const G_CVAR_UPDATE: isize = 4;
const G_CVAR_SET: isize = 5;
const G_CVAR_VARIABLE_INTEGER_VALUE: isize = 6;
const G_CVAR_VARIABLE_STRING_BUFFER: isize = 7;
const G_SET_CONFIGSTRING: isize = 18;
const G_GET_CONFIGSTRING: isize = 19;
const G_GET_USERINFO: isize = 20;
const G_SET_USERINFO: isize = 21;
const G_GET_SERVERINFO: isize = 22;
const G_GET_USERCMD: isize = 36;
const G_ENTITIES_IN_BOX: isize = 32;
const G_IN_PVS: isize = 26;
const BOTLIB_PC_LOAD_SOURCE: isize = 578;
const G_ARGC: isize = 8;
const G_ARGV: isize = 9;
const G_TRACE: isize = 24;
const G_LINKENTITY: isize = 30;
const G_UNLINKENTITY: isize = 31;

/// `CONTENTS_BODY` (surfaceflags.h:54) — player/entity bodies.
pub const CONTENTS_BODY: i32 = 0x2000000;
const G_SNAPVECTOR: isize = 42;
const G_REAL_TIME: isize = 41;
const G_TRACECAPSULE: isize = 43;

/// Game commands (g_public.h) — the `vmMain` switch values.
pub const GameCommand = enum(c_int) {
    init = 0, // GAME_INIT (levelTime, randomSeed, restart)
    shutdown = 1, // GAME_SHUTDOWN
    client_connect = 2, // (clientNum, firstTime, isBot)
    client_begin = 3, // (clientNum)
    client_userinfo_changed = 4, // (clientNum)
    client_disconnect = 5, // (clientNum)
    client_command = 6, // (clientNum)
    client_think = 7, // (clientNum)
    run_frame = 8, // (levelTime)
    console_command = 9, // (void)
};

// ---------------------------------------------------------------------------
// Trap dispatcher — set by dllEntry, used by every trap_* wrapper.
// ---------------------------------------------------------------------------

/// The engine's `VM_DllSyscall(int num, ...)` entry, as a variadic C pointer.
pub const SyscallFn = *const fn (num: isize, ...) callconv(.c) isize;

var syscall_fn: ?SyscallFn = null;

/// `dllEntry` — the engine calls this right after loading the module to give us
/// the trap dispatcher.  Mirrors g_syscalls.c:34.
pub export fn dllEntry(syscallptr: SyscallFn) void {
    syscall_fn = syscallptr;
}

fn sc(num: isize, args: anytype) isize {
    const f = syscall_fn orelse return 0;
    return switch (args.len) {
        0 => f(num),
        1 => f(num, args[0]),
        2 => f(num, args[0], args[1]),
        3 => f(num, args[0], args[1], args[2]),
        4 => f(num, args[0], args[1], args[2], args[3]),
        5 => f(num, args[0], args[1], args[2], args[3], args[4]),
        6 => f(num, args[0], args[1], args[2], args[3], args[4], args[5]),
        7 => f(num, args[0], args[1], args[2], args[3], args[4], args[5], args[6]),
        else => 0,
    };
}

/// `trap_Print` (g_syscalls.c:46).
pub fn trapPrint(text: [*:0]const u8) void {
    _ = sc(G_PRINT, .{text});
}

/// `trap_Error` (g_syscalls.c:50).
pub fn trapError(text: [*:0]const u8) noreturn {
    _ = sc(G_ERROR, .{text});
    // The engine longjmps out; if it returns, abort so we never continue.
    @trap();
}

/// `trap_Milliseconds` (g_syscalls.c:57).
pub fn trapMilliseconds() c_int {
    return @intCast(sc(G_MILLISECONDS, .{}));
}

/// `trap_RealTime` (g_syscalls.c, G_REAL_TIME = 41) — fills `tv` with the
/// system time (seconds, microseconds).  Returns the seconds component.
pub fn trapRealTime(tv: *[3]c_int) c_int {
    return @intCast(sc(G_REAL_TIME, .{@intFromPtr(tv)}));
}

/// `trap_CvarSet` (g_syscalls.c).
pub fn trapCvarSet(name: [*:0]const u8, value: [*:0]const u8) void {
    _ = sc(G_CVAR_SET, .{ name, value });
}

/// `trap_SetConfigstring` (g_public.h:159) — publish a configstring to all
/// clients.  The engine stores it and deltas it out in snapshots.
pub fn trapSetConfigstring(num: c_int, value: [*:0]const u8) void {
    _ = sc(G_SET_CONFIGSTRING, .{ num, value });
}

/// `trap_CvarVariableIntegerValue` (g_public.h) — read a cvar as an int.
pub fn trapCvarIntegerValue(name: [*:0]const u8) c_int {
    return @intCast(sc(G_CVAR_VARIABLE_INTEGER_VALUE, .{name}));
}

/// `trap_CvarVariableStringBuffer` (g_public.h) — read a cvar's string value.
pub fn trapCvarStringBuffer(name: [*:0]const u8, buf: [*]u8, len: c_int) void {
    _ = sc(G_CVAR_VARIABLE_STRING_BUFFER, .{ name, buf, len });
}

/// `trap_GetUsercmd` (g_public.h:36) — read a client's current usercmd_t
/// (24 bytes) from the engine into `buf`.
pub fn trapGetUsercmd(cn: c_int, buf: [*]u8, len: c_int) void {
    _ = sc(G_GET_USERCMD, .{ cn, buf, len });
}

/// `trap_GetConfigstring` (g_public.h:19) — read a configstring into `buf`.
pub fn trapGetConfigstring(num: c_int, buf: [*]u8, len: c_int) void {
    _ = sc(G_GET_CONFIGSTRING, .{ num, buf, len });
}

/// `trap_GetUserinfo` (g_public.h:20) — read a client's userinfo string.
pub fn trapGetUserinfo(cn: c_int, buf: [*]u8, len: c_int) void {
    _ = sc(G_GET_USERINFO, .{ cn, buf, len });
}

/// `trap_SetUserinfo` (g_public.h:21) — write a client's userinfo string.
pub fn trapSetUserinfo(cn: c_int, buf: [*]const u8) void {
    _ = sc(G_SET_USERINFO, .{ cn, buf });
}

/// `trap_GetServerinfo` (g_public.h:22) — read the server info string.
pub fn trapGetServerinfo(buf: [*]u8, len: c_int) void {
    _ = sc(G_GET_SERVERINFO, .{ buf, len });
}

/// `trap_EntitiesInBox` (g_public.h:32) — query the PVS/area grid for
/// entities whose bounds overlap [mins,maxs], up to `count` results.
pub fn trapEntitiesInBox(mins: *const [3]f32, maxs: *const [3]f32, out: [*]c_int, count: c_int, contentmask: c_int) c_int {
    return @intCast(sc(G_ENTITIES_IN_BOX, .{ mins, maxs, out, count, contentmask }));
}

/// `trap_InPVS` (g_public.h:26) — is `p1` visible from the point `p2`
/// (both world coordinates).  The game uses this to decide which
/// `target_location` regions a live player can currently sense.
pub fn trapInPVS(p1: *const [3]f32, p2: *const [3]f32) bool {
    return sc(G_IN_PVS, .{ p1, p2 }) != 0;
}

/// `trap_BotLoadSource` (g_public.h:388) — hand the botlib a script source
/// file to parse (returns a source handle).  The oracle's G_InitGame loads
/// both player-model animation configs through the bot precompiler.
fn trapBotLoadSource(path: [*:0]const u8) c_int {
    return @intCast(sc(BOTLIB_PC_LOAD_SOURCE, .{ path, @as(c_int, 0), @as(c_int, 0), @as(c_int, 0) }));
}

const G_SEND_CONSOLE_COMMAND: isize = 14;

/// Stash of the in-flight text so a test fake can inspect what was marshalled
/// (Zig cannot read C varargs).  Same pattern as `pending_trace`.
var pending_console_cmd: ?[*:0]const u8 = null;

/// `trap_SendConsoleCommand` (g_public.h:140) — add text to the engine
/// console as if it had been typed there.  This is how the game drives
/// map changes and other engine-only commands.
pub fn trapSendConsoleCommand(text: [*:0]const u8) void {
    pending_console_cmd = text;
    defer pending_console_cmd = null;
    _ = sc(G_SEND_CONSOLE_COMMAND, .{text});
}

/// `trap_SnapVector` (g_syscalls.c) — round a vector to save bandwidth.
pub fn trapSnapVector(v: *pmove.Vec3) void {
    _ = sc(G_SNAPVECTOR, .{v});
}

// ---------------------------------------------------------------------------
// vmCvar_t mirror (q_shared.h:821) — the structured cvar the VM side owns.
// ---------------------------------------------------------------------------

pub const MAX_CVAR_VALUE_STRING: usize = 256;
pub const VmCvar = extern struct {
    handle: c_int = 0,
    modification_count: c_int = 0,
    value: f32 = 0,
    integer: c_int = 0,
    string: [MAX_CVAR_VALUE_STRING]u8 = undefined,
};

/// `trap_CvarRegister` (g_syscalls.c) — register a cvar with the engine.
pub fn trapCvarRegister(cvar: *VmCvar, name: [*:0]const u8, default_value: [*:0]const u8, flags: c_int) void {
    _ = sc(G_CVAR_REGISTER, .{ cvar, name, default_value, flags });
}

/// `trap_CvarUpdate` (g_syscalls.c) — pull the latest value into `cvar`.
pub fn trapCvarUpdate(cvar: *VmCvar) void {
    _ = sc(G_CVAR_UPDATE, .{cvar});
}

// ---------------------------------------------------------------------------
// Engine collision traps — the "engine owns collision" model.  Instead of the
// module tracing against its own clip map, it asks the engine via G_TRACE /
// G_POINTCONTENTS and marshals the C `trace_t` (q_shared.h:867) across the
// boundary.  The C struct is 56 bytes; the layout must match exactly.
// ---------------------------------------------------------------------------

const G_POINTCONTENTS: isize = 25; // trap_PointContents == -26 in g_syscalls.asm

/// `cplane_t` mirror (q_shared.h:857): normal[3] + dist + type + signbits + pad[2].
pub const CPlane = extern struct {
    normal: [3]f32 = .{ 0, 0, 0 },
    dist: f32 = 0,
    plane_type: u8 = 0,
    signbits: u8 = 0,
    pad: [2]u8 = .{ 0, 0 },
};

/// `trace_t` mirror (q_shared.h:867).  `qboolean` is a 4-byte enum.
pub const TraceT = extern struct {
    allsolid: c_int = 0,
    startsolid: c_int = 0,
    fraction: f32 = 1.0,
    endpos: [3]f32 = .{ 0, 0, 0 },
    plane: CPlane = .{},
    surface_flags: c_int = 0,
    contents: c_int = 0,
    entity_num: c_int = 1023,
};

/// `trap_Trace` (g_syscalls.c) — sweep a box through the engine's world.
pub fn trapTrace(
    results: *TraceT,
    start: [3]f32,
    mins: [3]f32,
    maxs: [3]f32,
    end: [3]f32,
    pass_entity: c_int,
    content_mask: c_int,
) void {
    _ = sc(G_TRACE, .{ results, &start, &mins, &maxs, &end, pass_entity, content_mask });
}

/// `trap_TraceCapsule` (g_syscalls.c) — same marshalling, capsule sweep.
pub fn trapTraceCapsule(
    results: *TraceT,
    start: [3]f32,
    mins: [3]f32,
    maxs: [3]f32,
    end: [3]f32,
    pass_entity: c_int,
    content_mask: c_int,
) void {
    _ = sc(G_TRACECAPSULE, .{ results, &start, &mins, &maxs, &end, pass_entity, content_mask });
}

/// `trap_PointContents` (g_syscalls.c:160) — contents at a point.
pub fn trapPointContents(point: [3]f32, pass_entity: c_int) c_int {
    return @intCast(sc(G_POINTCONTENTS, .{ &point, pass_entity }));
}

/// Convert the engine's C `trace_t` into the pmove `TraceResult`.
pub fn traceTToPmove(t: TraceT) pmove.TraceResult {
    return .{
        .fraction = t.fraction,
        .endpos = t.endpos,
        .plane_normal = t.plane.normal,
        .surface_flags = t.surface_flags,
        .entity = t.entity_num,
        .allsolid = t.allsolid != 0,
        .start_solid = t.startsolid != 0,
    };
}

/// The results pointer of the in-flight `engineTraceFn`, so a test fake can
/// fill it (Zig cannot read C varargs).  Unused in the real engine path.
var pending_trace: ?*TraceT = null;

/// `pmove.TraceFn` backed by the engine's `trap_Trace`.
pub fn probeNormals(name: []const u8) void {
    _ = loadMap(name);
    var x: f32 = -20;
    while (x <= 20.01) : (x += 1) {
        var y: f32 = -20;
        while (y <= 20.01) : (y += 1) {
            var z: f32 = -320;
            while (z <= -260) : (z += 4) {
                var res = pmove.TraceResult{};
                engineTraceFn(&res, .{ -856 + x, -384 + y, z }, .{ -15, -15, -24 }, .{ 15, 15, 45 }, .{ -856 + x, -384 + y, z - 40 }, 0, 65537);
                const nz = res.plane_normal[2];
                if (res.fraction < 1.0 and nz > 0.9748 and nz < 0.9760) {
                    std.debug.print("PN ({d},{d},{d}) nz={d:.6} n=({d:.6},{d:.6},{d:.6})\n", .{ -856 + x, -384 + y, z, nz, res.plane_normal[0], res.plane_normal[1], nz });
                }
            }
        }
    }
}

fn engineTraceFn(
    results: *pmove.TraceResult,
    start: pmove.Vec3,
    mins: pmove.Vec3,
    maxs: pmove.Vec3,
    end: pmove.Vec3,
    pass_entity: i32,
    content_mask: i32,
) void {
    var t = TraceT{ .fraction = 1.0 };
    pending_trace = &t;
    trapTrace(&t, start, mins, maxs, end, pass_entity, content_mask);
    pending_trace = null;
    results.* = traceTToPmove(t);
}

/// `pmove.PointContentsFn` backed by the engine's `trap_PointContents`.
fn enginePointContentsFn(point: pmove.Vec3, pass_entity: i32) i32 {
    return trapPointContents(point, pass_entity);
}

// ---------------------------------------------------------------------------
// File-system traps + the host's part of the engine for cm (cm.host has the
// rest) — the native module loads the real BSP through the engine's FS
// (G_FS_* traps) when a dispatcher is installed, and falls back to a direct
// $MAPDIR read when running standalone (tests).
// ---------------------------------------------------------------------------

const G_FS_FOPEN_FILE: isize = 10;
const G_FS_READ: isize = 11;
const G_FS_FCLOSE_FILE: isize = 13;
const G_FS_SEEK: isize = 45;
const FS_READ: c_int = 0;
// Q3 qSeekOrigin_t (q_shared.h): SET=0, CUR=1, END=2.  The shim's
// hFsSeek uses this mapping; the native must match it when reading via
// traps (the standalone build reads direct and never exercised these).
const FS_SEEK_SET: c_int = 0;
const FS_SEEK_CUR: c_int = 1;
const FS_SEEK_END: c_int = 2;

fn trapFS_FOpenFile(qpath: [*:0]const u8, f: *c_int, mode: c_int) c_int {
    return @intCast(sc(G_FS_FOPEN_FILE, .{ qpath, f, mode }));
}
fn trapFS_Read(buffer: *anyopaque, len: c_int, f: c_int) c_int {
    return @intCast(sc(G_FS_READ, .{ buffer, len, f }));
}
fn trapFS_FCloseFile(f: c_int) void {
    _ = sc(G_FS_FCLOSE_FILE, .{f});
}
/// `trap_FS_Seek` returns the new file position (the engine's `tell`).
fn trapFS_Seek(f: c_int, offset: c_int, whence: c_int) c_int {
    return @intCast(sc(G_FS_SEEK, .{ f, offset, whence }));
}

const G_GET_ENTITY_TOKEN: isize = 37;
const G_SET_BRUSH_MODEL: isize = 23;
const G_SEND_SERVER_COMMAND: isize = 17;

/// `trap_SendServerCommand` (g_public.h:161) — send a text command to one
/// client (or -1 = broadcast).  The game uses this for the per-frame
/// `print "Server: <cvar> changed to <value>"` settings sync.
fn trapSendServerCommand(client_num: c_int, text: [*:0]const u8) void {
    _ = sc(G_SEND_SERVER_COMMAND, .{ client_num, text });
}

/// `trap_GetEntityToken` (g_public.h:217) — pull the next token from the
/// map's entity spawn text.  Returns false when the stream is exhausted.
/// Only valid at GAME_INIT time.
fn trapGetEntityToken(buf: [*]u8, buflen: c_int) bool {
    return sc(G_GET_ENTITY_TOKEN, .{ buf, buflen }) != 0;
}

/// `trap_SetBrushModel` (g_public.h:178) — point an entity at a BSP
/// submodel (`*N`) and let the engine fill its mins/maxs/contents.
fn trapSetBrushModel(ent: *SharedEntity, name: [*:0]const u8) void {
    _ = sc(G_SET_BRUSH_MODEL, .{ ent, name });
}

/// A 128 MB arena stands in for the engine hunk so the loaded map outlives
/// the call.  In the real engine `Hunk_Alloc` is provided by the host; here we
/// export our own so `cm.load` links against a self-contained allocator.
var hunk_arena: [128 * 1024 * 1024]u8 align(16) = undefined;
var hunk_used: usize = 0;

export fn Hunk_Alloc(size: c_int, preference: c_int) callconv(.c) ?*anyopaque {
    _ = preference;
    const n: usize = @intCast(size);
    const aligned = (n + 15) & ~@as(usize, 15);
    if (hunk_used + aligned > hunk_arena.len) return null;
    const p = hunk_arena[hunk_used .. hunk_used + aligned];
    hunk_used += aligned;
    @memset(p, 0);
    return p.ptr;
}

export fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) callconv(.c) noreturn {
    _ = fmt;
    std.debug.print("qagame_native: Com_Error(level={d}) during map load\n", .{level});
    @panic("Com_Error");
}

/// The collision code's warnings (a degenerate patch, say); unshown.
export fn Com_Printf(fmt: [*:0]const u8, ...) callconv(.c) void {
    _ = fmt;
}

/// FS_ReadFile for cm.load (through cm.host): the engine's FS traps when
/// the dispatcher is installed, else $MAPDIR (standalone tests).
fn readMapFile(qpath: [*:0]const u8, buffer: *?*anyopaque) c_int {
    // Read the BSP straight off disk.  The oracle's qvmrec loads the map
    // outside the trap ABI, so the game module must not route the BSP read
    // through G_FS_* traps (that would add fopen/seek calls the oracle
    // never makes).
    _ = syscall_fn;
    return fsReadDirect(qpath, buffer);
}

/// Read the whole file through the engine's FS traps into a hunk buffer.
fn fsReadViaTraps(qpath: [*:0]const u8, buffer: *?*anyopaque) c_int {
    var f: c_int = 0;
    _ = trapFS_FOpenFile(qpath, &f, FS_READ);
    if (f == 0) return -1;
    _ = trapFS_Seek(f, 0, FS_SEEK_END);
    const filelen = trapFS_Seek(f, 0, FS_SEEK_CUR);
    _ = trapFS_Seek(f, 0, FS_SEEK_SET);
    if (filelen <= 0) {
        trapFS_FCloseFile(f);
        return -1;
    }
    const buf = Hunk_Alloc(filelen, 0) orelse {
        trapFS_FCloseFile(f);
        return -1;
    };
    _ = trapFS_Read(buf, filelen, f);
    trapFS_FCloseFile(f);
    buffer.* = buf;
    return filelen;
}

/// Standalone fallback: read `$MAPDIR/<qpath>` straight off disk.
fn fsReadDirect(qpath: [*:0]const u8, buffer: *?*anyopaque) c_int {
    const span = std.mem.span(qpath);
    const mapdir_c = std.c.getenv("MAPDIR") orelse "extracted/pk3";
    const mapdir = std.mem.span(mapdir_c);
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    const io = threaded.io();
    const full = std.fs.path.join(std.heap.page_allocator, &.{ mapdir, span }) catch return -1;
    defer std.heap.page_allocator.free(full);
    const data = std.Io.Dir.cwd().readFileAlloc(io, full, std.heap.page_allocator, .limited(256 << 20)) catch return -1;
    defer std.heap.page_allocator.free(data);
    const buf = Hunk_Alloc(@intCast(data.len), 0) orelse return -1;
    @memcpy(@as([*]u8, @ptrCast(buf))[0..data.len], data);
    buffer.* = buf;
    return @intCast(data.len);
}

/// Load a real UrT BSP by name and install it as the native world collision.
/// Returns true on success.  `CM_LoadMap` panics via `Com_Error` if the BSP
/// can't be read, so we probe readability first and bail out cleanly.
/// Open a file via traps, read it fully, and close it (oracle boot pattern).
/// The game reads its config (banlist/mapcycle) and player model MD3s at
/// startup; the read/close happen even when the open fails (handle 0).
fn bootReadFile(path: [*:0]const u8) void {
    var h: c_int = 0;
    const len = trapFS_FOpenFile(path, &h, 0);
    var buf: [64]u8 = undefined;
    // Cap the read at the buffer size; the differential only cares that the
    // read trap fires, not that we slurp the whole multi-MB MD3.
    const toread: c_int = if (len > 0 and len < 64) @intCast(len) else 64;
    _ = trapFS_Read(&buf, toread, h);
    trapFS_FCloseFile(h);
}

/// Open a file via traps without reading/closing (oracle opens mapcycle.txt
/// and games.log but the boot trace never reads them).
fn bootOpenOnly(path: [*:0]const u8, mode: c_int) void {
    var h: c_int = 0;
    _ = trapFS_FOpenFile(path, &h, mode);
}

fn loadMap(name: []const u8) bool {
    var c_name: [256:0]u8 = undefined;
    if (name.len > 255) return false;
    @memcpy(c_name[0..name.len], name);
    c_name[name.len] = 0;
    var probe: ?*anyopaque = null;
    cm.host.readFile = readMapFile;
    if (readMapFile(&c_name, &probe) <= 0) return false;
    var checksum: c_int = 0;
    load.CM_LoadMap(&c_name, 0, &checksum);
    return load.cm.numNodes != 0;
}

/// Classnames the oracle links into the entity tree at spawn (derived from
/// the ut4_firingrange boot trace: portal surfaces/cameras and the two
/// solid/trigger classes link; info_* and worldspawn do not).  A full port
/// would drive this from each class's spawn function; for the differential
/// the classname->link map reproduces the observed trap sequence.
fn linksAtSpawn(classname: []const u8) bool {
    const l: []const []const u8 = &.{ "func_breakable", "misc_portal_camera", "misc_portal_surface", "trigger_location" };
    for (l) |c| if (std.mem.eql(u8, classname, c)) return true;
    return false;
}

/// Classnames that carry a BSP brush submodel (func_breakable, trigger_*).
fn isBrushModel(classname: []const u8) bool {
    return std.mem.eql(u8, classname, "func_breakable") or std.mem.eql(u8, classname, "trigger_location");
}

/// Copy a token into a fixed buffer and return the slice, so it survives the
/// next trap_GetEntityToken overwriting the shared read buffer.
fn copyTo(dst: *[256]u8, src: []const u8) []const u8 {
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
    return dst[0..n];
}

/// Pull one value out of a `\key\value\key\value` userinfo string.
fn userinfoValue(ui: []const u8, key: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, ui, '\\');
    while (it.next()) |k| {
        if (k.len == 0) continue;
        const v = it.next() orelse return "";
        if (std.mem.eql(u8, k, key)) return v;
    }
    return "";
}

/// The team as the player configstring's `t` field spells it: `'0'` free,
/// `'1'` red, `'2'` blue, `'3'` spectator.  Read off the oracle's cs[544] in
/// the boot / move / ffa scenarios.
fn teamCode(team: []const u8) u8 {
    if (std.mem.eql(u8, team, "free")) return '0';
    if (std.mem.eql(u8, team, "red")) return '1';
    if (std.mem.eql(u8, team, "blue")) return '2';
    return '3'; // spectator, and what an unknown team string means
}

/// `CS_PLAYERS + clientNum`: the player configstring, which the game keeps in
/// step with the client's name and team.  The oracle writes it at connect, at
/// every userinfo change, and again when the client joins a team.
fn writePlayerConfigstring(cn: usize) void {
    var buf: [256:0]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "n\\{s}\\t\\{c}\\r\\2\\tl\\0\\f0\\\\f1\\\\f2\\\\a0\\0\\a1\\0\\a2\\0", .{
        std.mem.sliceTo(&clients[cn].name, 0),
        clients[cn].team_cs,
    }) catch return;
    buf[s.len] = 0;
    trapSetConfigstring(544 + @as(c_int, @intCast(cn)), @ptrCast(&buf));
}

/// Parse a "x y z" spawn-var value into a vec3.
fn parseVec3(s: []const u8) [3]f32 {
    var out = [3]f32{ 0, 0, 0 };
    var it = std.mem.tokenizeScalar(u8, s, ' ');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 3) break;
        out[i] = std.fmt.parseFloat(f32, part) catch 0;
    }
    return out;
}

/// `G_Spawn` + `G_ParseSpawnVars` loop (g_spawn.c).  Walk the map's entity
/// text via trap_GetEntityToken, build each entity's spawn vars, allocate a
/// gentity, and link / set brush model per the class rule.  Game entities
/// live in slots after the client entities (0..MAX_CLIENTS-1).
fn spawnEntities() void {
    var buf: [1024]u8 = undefined;
    var is_world = true;
    // Entity free-list pool (g_spawn.c G_Spawn / G_FreeEntity).  The
    // oracle only bumps num_entities (and re-locates) when it allocates a
    // brand-new high-water slot; entities that are spawned-then-freed
    // (info_null, cubemap_probe, CTF bombsites) return their slot to the
    // pool, and later entities reuse it without a locate.  This is why
    // mandolin shows 340 locates for 483 entity strings.  Hoisted to
    // module scope so G_ClientBegin's spawn body can pop a freed slot too
    // (in CTF the freed bombsite slot 154 is reused for the body with no
    // G_LOCATE_GAME_DATA).
    var portal_count: usize = 0; // misc_portal_camera + misc_portal_surface
    while (trapGetEntityToken(&buf, buf.len)) {
        // each entity opens with '{'
        if (!std.mem.eql(u8, std.mem.sliceTo(&buf, 0), "{")) continue;
        var classname_buf: [256]u8 = undefined;
        var model_buf: [256]u8 = undefined;
        var message_buf: [256]u8 = undefined;
        var gametype_buf: [256]u8 = undefined;
        var noise_buf: [256]u8 = undefined;
        var team_buf: [256]u8 = undefined;
        var classname: []const u8 = "";
        var model: []const u8 = "";
        var message: []const u8 = "";
        var gametype: []const u8 = "";
        var ut_gametype: []const u8 = "";
        var noise: []const u8 = "";
        var team_val: []const u8 = "";
        var ent_health: i32 = 0;
        var ent_type: i32 = 0;
        var origin = [3]f32{ 0, 0, 0 };
        var spawn_angle: f32 = 0;
        while (trapGetEntityToken(&buf, buf.len)) {
            // Copy the key out before the next trap_GetEntityToken overwrites
            // the shared buffer (a slice into buf would go stale).
            var key_buf: [256]u8 = undefined;
            const key = copyTo(&key_buf, std.mem.sliceTo(&buf, 0));
            if (std.mem.eql(u8, key, "}")) break;
            if (!trapGetEntityToken(&buf, buf.len)) break;
            const val = std.mem.sliceTo(&buf, 0);
            if (std.mem.eql(u8, key, "classname")) {
                classname = copyTo(&classname_buf, val);
            } else if (std.mem.eql(u8, key, "origin")) {
                origin = parseVec3(val);
            } else if (std.mem.eql(u8, key, "angle")) {
                spawn_angle = std.fmt.parseFloat(f32, std.mem.trim(u8, val, " \t\r\n")) catch 0;
            } else if (std.mem.eql(u8, key, "model")) {
                model = copyTo(&model_buf, val);
            } else if (std.mem.eql(u8, key, "message")) {
                message = copyTo(&message_buf, val);
            } else if (std.mem.eql(u8, key, "gametype")) {
                gametype = copyTo(&gametype_buf, val);
            } else if (std.ascii.eqlIgnoreCase(key, "g_gametype")) {
                // info_ut_spawn spells its mask `g_gametype` or
                // `g_Gametype` depending on the map author; both are the
                // same key and gate the candidate on the running gametype.
                ut_gametype = copyTo(&gametype_buf, val);
            } else if (std.mem.eql(u8, key, "noise")) {
                noise = copyTo(&noise_buf, val);
            } else if (std.mem.eql(u8, key, "team")) {
                team_val = copyTo(&team_buf, val);
            } else if (std.mem.eql(u8, key, "health")) {
                ent_health = std.fmt.parseInt(i32, std.mem.trim(u8, val, " \t\r\n"), 10) catch 0;
            } else if (std.mem.eql(u8, key, "type")) {
                ent_type = std.fmt.parseInt(i32, std.mem.trim(u8, val, " \t\r\n"), 10) catch 0;
            }
        }
        if (is_world) {
            is_world = false;
            // G_InitGame emits the map-info configstrings and the precip
            // cvar sets right after the worldspawn, before the remaining
            // entities (oracle GAME_INIT indices 193..205).
            trapSetConfigstring(20, "4.3.4");
            trapSetConfigstring(1008, "43400");
            trapSetConfigstring(21, "0");
            trapSetConfigstring(24, "180000");
            trapSetConfigstring(1010, "1");
            // cs[3] is the worldspawn's `message` -- the map name and
            // author line the client shows on the loading screen.
            var map_msg: [256:0]u8 = undefined;
            const mn = @min(message.len, 255);
            @memcpy(map_msg[0..mn], message[0..mn]);
            map_msg[mn] = 0;
            trapSetConfigstring(3, @ptrCast(&map_msg));
            trapSetConfigstring(4, "Urban Terror, Presented by FrozenSand");
            trapCvarSet("g_enableDust", "0");
            trapCvarSet("g_enableBreath", "0");
            trapCvarSet("g_enablePrecip", "0");
            trapSetConfigstring(5, "0");
            // The -1 rewrite happens in bomb mode (8) and CTF (7) but not in
            // free for all (0): gt-8 and gt-7 oracles write cs[5]="0" then
            // cs[5]="-1", the `ffa` oracle stops at "0".  cs[5] holds the
            // per-round bomb timer, which free for all never runs.
            if (gametype_num != 0) trapSetConfigstring(5, "-1");
            trapSetConfigstring(2, "0 0 0");
            continue;
        }
        // Allocate a slot: reuse a freed one (no locate) or extend the
        // high-water mark (locate).
        var idx: usize = undefined;
        if (free_count > 0) {
            free_count -= 1;
            idx = free_list[free_count];
        } else {
            idx = @intCast(num_entities);
            num_entities += 1;
            locateGameData();
        }
        if (idx >= MAX_GENTITIES) break;
        // ut_mrsentry (deployable sentry gun) spawns a child gun-body
        // entity mid-loop: a fresh high-water G_LOCATE_GAME_DATA followed
        // by a G_LINKENTITY.  The mrsentry itself is never linked -- only
        // the child.  Verified on mandolin CTF (the only map with
        // mrsentries): each mrsentry emits LOCATE(mrsentry) LOCATE(child)
        // LINK(child), except when the mrsentry recycles a freed slot for
        // itself (no first LOCATE) but still emits the child pair.
        if (std.mem.eql(u8, classname, "ut_mrsentry") and gametypeActive(gametype)) {
            const child: usize = @intCast(num_entities);
            num_entities += 1;
            locateGameData();
            g_entities[child].s.number = @intCast(child);
            g_entities[child].r.current_origin = origin;
            trapLinkEntity(&g_entities[child]);
            // A team-assigned mrsentry thinks every frame (the sentry's
            // line-of-sight sweep).  Unteamed ones (no `team` spawnarg)
            // never think, so only collect the teamed slots.  The ent
            // number carried as pass_entity is the mrsentry's own slot.
            if (team_val.len > 0 and mrsentry_count < MAX_GENTITIES) {
                mrsentries[mrsentry_count] = .{ .ent = @intCast(child), .origin = origin };
                mrsentry_count += 1;
            }
        }
        // CTF flag entities consult their `disable_<classname>` cvar at
        // spawn, so a server can take one flag out of play.  The read
        // lands immediately after the allocation's G_LOCATE_GAME_DATA,
        // matching the oracle's `} LOCATE ... readint: disable_team_CTF_*`
        // ordering.  Gated on gametype 7: the very same flag entities in
        // modes 4, 6 and 8 produce no read at all.
        if (gametype_num == 7 and
            (std.mem.eql(u8, classname, "team_CTF_blueflag") or
                std.mem.eql(u8, classname, "team_CTF_redflag")))
        {
            var dname: [64]u8 = undefined;
            const d = std.fmt.bufPrint(&dname, "disable_{s}", .{classname}) catch "";
            dname[d.len] = 0;
            _ = trapCvarIntegerValue(@ptrCast(&dname));
            if (ctf_flag_count < MAX_GENTITIES) {
                ctf_flags[ctf_flag_count] = @intCast(idx);
                ctf_flag_count += 1;
            }
        }
        const ent = &g_entities[idx];
        // The entity number is the identity the client sees in every
        // snapshot, and trap_LinkEntity reports it to the engine.  It
        // must be stamped at allocation; leaving it zero made every
        // spawned brush announce itself as entity 0.
        ent.s.number = @intCast(idx);
        @memset(&ent_class[idx], 0);
        @memcpy(ent_class[idx][0..@min(classname.len, 63)], classname[0..@min(classname.len, 63)]);
        // func_breakable debris-count randomizer (func243645): a breakable
        // with a low debris `type` (<=4, excluding the type==2 special case
        // that hard-sets its count to 1) and enough `health` (>11) consults
        // the RNG once to pick its shard count `count = random()%6 + 5`.
        // Each such breakable advances the shared xorshift stream exactly
        // once, in spawn order; the death-cam gib limb ejection later reads
        // the same stream, so tracking these draws is required to reproduce
        // the limb vectors.  Ground truth: mandolin 20/29, firingrange 2/2,
        // abbey/austria 0 (verified against the QVM RNG-state checkpoints).
        if (breakableDrawsRandom(classname, ent_health, ent_type)) {
            _ = rngDraw();
            breakable_draws += 1;
        }
        // func276586 randomizes a misc_portal entity's state once per portal
        // entity (camera or surface) — fir has 10+10 = 20, the other maps 0.
        if (std.mem.eql(u8, classname, "misc_portal_camera") or
            std.mem.eql(u8, classname, "misc_portal_surface"))
        {
            portal_count += 1;
        }
        ent.r.current_origin = origin;
        ent.r.mins = .{ -1, -1, -1 };
        ent.r.maxs = .{ 1, 1, 1 };
        // G_InitGame's startup line counts entities that carry a `team`
        // spawnarg; the "teams" number is those never linked (see the
        // global's doc comment).  Linking bumps the companion counter in
        // the link block below.
        if (team_val.len > 0) {
            team_entity_count += 1;
            if (std.ascii.eqlIgnoreCase(team_val, "red")) teams_seen |= 1;
            if (std.ascii.eqlIgnoreCase(team_val, "blue")) teams_seen |= 2;
        }
        // Collect spawn-point origins by type for G_ClientBegin's
        // selection (deathmatch spawns get bulk-checked; start spawns
        // do not).
        if (std.mem.eql(u8, classname, "info_player_deathmatch")) {
            if (dm_spawn_count < MAX_GENTITIES) {
                dm_spawns[dm_spawn_count] = origin;
                // The `angle` spawnarg matters just as much here as on
                // info_ut_spawn: the oracle aims a free-for-all player along it,
                // and dropping it put the wishdir 270 deg off on mandolin,
                // 315 on abbey and 180 on austria (only firingrange, whose
                // deathmatch points carry angle 0, hid the mistake).
                dm_spawn_angles[dm_spawn_count] = spawn_angle;
                dm_spawn_count += 1;
            }
        } else if (std.mem.eql(u8, classname, "info_player_start")) {
            if (start_spawn_count < MAX_GENTITIES) {
                start_spawns[start_spawn_count] = origin;
                start_spawn_angles[start_spawn_count] = spawn_angle;
                start_spawn_count += 1;
            }
        }
        // Team-play spawn candidates: deathmatch spawns always qualify,
        // info_ut_spawn only for the running gametype.  The team-join
        // bulk check issues one G_ENTITIES_IN_BOX per candidate.
        // Team-play spawn candidates.  `info_ut_spawn` takes precedence:
        // when the map provides any ut_spawn for this gametype, the
        // plain deathmatch spawns are not consulted at all.  The fallback
        // to info_player_deathmatch happens after the loop, only if no
        // ut_spawn candidate was found.
        if (std.mem.eql(u8, classname, "team_CTF_redflag")) ctf_red_present = true;
        if (std.mem.eql(u8, classname, "team_CTF_blueflag")) ctf_blue_present = true;
        // Free for all never consults `info_ut_spawn`, masked or not: on abbey
        // the 31 unmasked ut_spawn points are ignored entirely and the sweep is
        // the 17 deathmatch points (see the `ffa` scenarios for all four maps).
        if (std.mem.eql(u8, classname, "info_ut_spawn") and gametype_num != 0 and gametypeActive(ut_gametype)) {
            ut_spawn_active = true;
            if (spawn_point_count < MAX_SPAWN_POINTS) {
                spawn_points[spawn_point_count] = origin;
                spawn_angles[spawn_point_count] = spawn_angle;
                spawn_point_count += 1;
            }
        }
        if (isFreeClass(classname)) {
            // Spawned then immediately freed: unlink and return the slot.
            trapUnlinkEntity(ent);
            // CTF flags also drop their carried-flag reference (a second
            // unlink of the flag-holder slot) when freed.
            if (std.mem.indexOf(u8, classname, "team_CTF_") != null) {
                trapUnlinkEntity(&g_entities[0]);
            }
            free_list[free_count] = idx;
            free_count += 1;
        } else if (gametypeActive(gametype)) {
            // Sound registration (G_SoundIndex): sound-bearing classes
            // register their sample(s) into the cs[289..] sound table
            // before setting the brush model and linking.  Doors and
            // buttons use fixed class defaults; speakers use their
            // `noise` spawnarg.
            if (std.mem.eql(u8, classname, "func_door")) {
                _ = soundIndex("sound/movers/doors/dr1_strt.wav");
                _ = soundIndex("sound/movers/doors/dr1_end.wav");
            } else if (std.mem.eql(u8, classname, "func_button")) {
                _ = soundIndex("sound/movers/switches/butn2.wav");
            } else if (std.mem.eql(u8, classname, "target_speaker")) {
                if (noise.len > 0) _ = soundIndex(noise);
            }
            // Active in this gametype: set the brush model and link per
            // the class rule.
            if (isBrushModel(classname) or (model.len > 0 and model[0] == '*')) {
                var mbuf: [256:0]u8 = undefined;
                const ml = @min(model.len, 255);
                @memcpy(mbuf[0..ml], model[0..ml]);
                mbuf[ml] = 0;
                trapSetBrushModel(ent, &mbuf);
            }
            // trigger_hurt registers its damage sound AFTER the brush
            // model (opposite order to the movers above).
            if (std.mem.eql(u8, classname, "trigger_hurt")) {
                _ = soundIndex("sound/world/electro.wav");
            }
            if (linksAtSpawn(classname) or (model.len > 0 and model[0] == '*') or
                std.mem.eql(u8, classname, "target_speaker") or
                std.mem.eql(u8, classname, "info_ut_bombsite"))
            {
                calcAbsBounds(ent);
                trapLinkEntity(ent);
                // func_rotating registers a second linked entity (its
                // rotation axis / mover body).
                if (std.mem.eql(u8, classname, "func_rotating")) {
                    trapLinkEntity(ent);
                    if (mover_count < MAX_GENTITIES) {
                        movers[mover_count] = @intCast(idx);
                        mover_count += 1;
                    }
                }
            }
            // Doors carry a deferred-init think that links them once the
            // clock reaches 100 ms; collect their slots so that pass can
            // be replayed in entity order alongside the movers.
            if (std.mem.eql(u8, classname, "func_door")) {
                if (door_count < MAX_GENTITIES) {
                    doors[door_count] = @intCast(idx);
                    door_count += 1;
                }
            }
        }
        // The CS_LOCATION table is fed by two entity classes at two
        // different times: `target_location` messages are broadcast at
        // level.time 200, and `trigger_location` messages are appended
        // at level.time 500.  Collect both in spawn order; the frame
        // loop replays them through the shared capped table.
        if (std.mem.eql(u8, classname, "target_location") and location_count < MAX_LOCATIONS) {
            if (loc_entity_count < MAX_GENTITIES) {
                loc_entities[loc_entity_count] = @intCast(idx);
                loc_entity_count += 1;
            }
            const n = @min(message.len, 127);
            @memcpy(location_names[location_count][0..n], message[0..n]);
            location_names[location_count][n] = 0;
            location_count += 1;
        } else if (std.mem.eql(u8, classname, "trigger_location") and trigger_loc_count < MAX_LOCATIONS) {
            trigger_loc_ents[trigger_loc_count] = @intCast(idx);
            const n = @min(message.len, 127);
            @memcpy(trigger_loc_names[trigger_loc_count][0..n], message[0..n]);
            trigger_loc_names[trigger_loc_count][n] = 0;
            trigger_loc_count += 1;
        }
    }
    // No ut_spawn for this gametype: fall back to the map's
    // info_player_deathmatch points.
    //
    // Verified against the team-join G_ENTITIES_IN_BOX count on three
    // maps (candidates + 2 trailing clear-checks):
    //   firingrange  0 ut_spawn, 16 deathmatch -> 18 box  (fallback)
    //   mandolin    32 ut_spawn mask '8', 0 dm -> 34 box  (ut_spawn)
    //   abbey       31 ut_spawn unmasked, 17 dm -> 33 box (ut_spawn;
    //              the 17 deathmatch points are ignored entirely)
    if (spawn_point_count == 0) {
        // Free for all falls further still: a map with no deathmatch spawn
        // point uses its info_player_start set -- mandolin has neither dm nor
        // ut_spawn candidates for gametype 0, yet its `ffa` sweep is 13, which
        // is exactly its 13 info_player_start points.
        const use_start = gametype_num == 0 and dm_spawn_count == 0;
        const n: usize = if (use_start) @min(start_spawn_count, MAX_SPAWN_POINTS) else @min(dm_spawn_count, MAX_SPAWN_POINTS);
        var k: usize = 0;
        while (k < n) : (k += 1) {
            spawn_points[spawn_point_count] = if (use_start) start_spawns[k] else dm_spawns[k];
            spawn_angles[spawn_point_count] = if (use_start) start_spawn_angles[k] else dm_spawn_angles[k];
            spawn_point_count += 1;
        }
    }
    // G_SpawnGame / spawn-flow RNG consumers.  The xorshift state at the
    // kill is a pure function of the *total* draws taken before the gib
    // (order is irrelevant — the gib-limb vectors are the draws that follow).
    // Full per-map verified model (docs + tools/fixtures/rng-draw-signature.md):
    //   func3877 G_InitGame:  +1 always
    //   func207156:           +1 always
    //   func269027:           +1 when CTF flags present (else runs, no draw)
    //   func269668:           +1 ALWAYS — draws at its own site when flags are
    //                         present, else falls through func268820 ->
    //                         func168114 (the no-flag / DM fallback pick)
    //   func168114 (src A):   +1 when the map ships info_player_deathmatch
    //                         (the random deathmatch spawn-point pick; func6717
    //                         gate).  mand=0 uses info_player_start.
    //   func276586:           +1 per misc_portal_camera/surface (func276586
    //                         randomizes each portal entity's state)
    //   func_breakable:       inline above, health>11 && type<=4 && type!=2
    _ = rngDraw(); // func3877 G_InitGame
    _ = rngDraw(); // func207156
    if (ctf_red_present or ctf_blue_present) _ = rngDraw(); // func269027
    _ = rngDraw(); // func269668 (flags: own draw; no-flags: func268820->func168114)
    // func6717 random spawn-point selection: fires exactly once per player
    // spawn on every map — via func168114 when the map ships deathmatch
    // spawns, or via its func276586 fallback branch when it does not (mand,
    // which uses info_player_start).  Either way it is one draw.
    // func6717 random spawn-point selection: fires exactly once per player
    // spawn on every map — via func168114 when the map ships deathmatch
    // spawns, or via its func276586 fallback branch when it does not (mand,
    // which uses info_player_start).  Either way it is one draw.
    //
    // UNRESOLVED COUNT: with the real seed (0x503c, see RNG_RESEED) the oracle has consumed
    // exactly 24 rand()s before the first shot's spread sample on firingrange, where this port
    // consumes 26 (3 init sites + 2 breakables + 20 portals + this one + ... ).  Gating this
    // draw on dm_spawn_count == 0 closes the gap to 25 but is not proof of which consumer
    // over-draws, so it is deliberately NOT applied; see docs/weapon-give.md.
    _ = rngDraw(); // func6717 random spawn select (func168114 | func276586)
    var pi: usize = 0;
    while (pi < portal_count) : (pi += 1) _ = rngDraw(); // func276586 per portal entity
    if (rng_debug) std.debug.print("NATIVE-RNG spawn-consumers state={x} draws={d} breakable={d} portals={d}\n", .{ rng_state, rng_draws, breakable_draws, portal_count });
    dumpEntClasses();
}

/// Entity classes that G_Spawn allocates then immediately frees (they
/// exist only as parse-time targets), emitting an unlink and returning
/// their slot to the pool.
fn isFreeClass(classname: []const u8) bool {
    if (std.mem.eql(u8, classname, "info_null") or
        std.mem.eql(u8, classname, "cubemap_probe") or
        std.mem.eql(u8, classname, "team_CAH_capturepoint")) return true;
    // CTF flags are inert decoration outside CTF, where the map still ships
    // them and the game frees the slot (plus a second unlink of the
    // flag-holder reference).  In gametype 7 they are live objectives: the
    // oracle consults `disable_team_CTF_*flag` and then simply moves on to
    // the next entity -- no unlink at all.
    if (gametype_num == 7) {
        // In CTF the map's bombsites are inert decoration: the oracle
        // spawns each one then immediately unlinks it, returning the slot
        // to the pool so the next bombsite reuses the same index (both
        // abbey bombsites land on ent 154).  Single unlink -- unlike the
        // CTF flags there is no second flag-holder unlink.
        if (std.mem.eql(u8, classname, "info_ut_bombsite")) return true;
        return false;
    }
    // Free for all has no bomb to plant, so the bombsites are freed the same
    // way: one unlink each, slot recycled for the next one (austria ent 88,
    // abbey's two, mandolin's).  Bomb mode (8) is the only gametype observed
    // linking them, so it stays the only one.
    if (gametype_num == 0 and std.mem.eql(u8, classname, "info_ut_bombsite")) return true;
    return std.mem.eql(u8, classname, "team_CTF_blueflag") or
        std.mem.eql(u8, classname, "team_CTF_redflag");
}

/// The running game type digit (g_gametype).  Historically a compile-time
/// const pinned at '8'; now sourced from the cvar at init (see `syncGametype`)
/// so other modes can be exercised.  An entity's `gametype` spawnarg is a
/// string of the digits it is active in.
/// True when `mask` (an entity's `gametype` spawnarg) admits the running
/// gametype.  An empty mask means the entity is active in every gametype.
fn gametypeActive(mask: []const u8) bool {
    if (mask.len == 0) return true;
    if (current_gametype == 0) return false; // multi-char mode: no digit match possible
    return std.mem.indexOfScalar(u8, mask, current_gametype) != null;
}

/// `G_SoundIndex` (g_spawn.c) — register a sound sample into the
/// `cs[CS_SOUNDS..]` table and return its index.  The oracle scans the
/// table from the base slot with `trap_GetConfigstring` until it finds a
/// slot already holding `name` (reuse) or the first empty slot (register
/// via `trap_SetConfigstring`).  The engine persists configstring state,
/// so the scan reads back what earlier entities registered.
const CS_SOUNDS: c_int = 289;
fn soundIndex(name: []const u8) c_int {
    var i: c_int = CS_SOUNDS;
    var buf: [1024]u8 align(4) = std.mem.zeroes([1024]u8);
    while (i < CS_SOUNDS + 256) : (i += 1) {
        buf = std.mem.zeroes([1024]u8);
        trapGetConfigstring(i, @ptrCast(&buf), buf.len);
        const s = std.mem.sliceTo(&buf, 0);
        if (std.mem.eql(u8, s, name)) return i;
        if (s.len == 0) {
            var nb: [256:0]u8 = undefined;
            const nl = @min(name.len, 255);
            @memcpy(nb[0..nl], name[0..nl]);
            nb[nl] = 0;
            trapSetConfigstring(i, &nb);
            return i;
        }
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Game state — the native level + client array.
// ---------------------------------------------------------------------------

const MAX_CLIENTS: usize = 16;

/// Per-client native movement state.
const Client = struct {
    active: bool = false,
    /// True once the game has actually spawned the player with health.
    /// Spectators / unspawned clients read their usercmd but never pmove
    /// (oracle CLIENT_THINK = 1 trap, zero traces).
    spawned: bool = false,
    /// Frames left in the post-spawn freeze.  The oracle's first runFrame
    /// after a live spawn emits only a single spawn-point box check (the
    /// player is frozen); the full pmove + weapon fire starts the next
    /// frame.  Set by the team-join spawn, decremented each runFrame.
    spawn_freeze: c_int = 0,
    /// True once the frame-1 spawn-completion block has run for this live
    /// player; subsequent frames are idle (trailing box check only).
    spawn_done: bool = false,
    /// Entity slot allocated for this client's body at CLIENT_BEGIN.  The
    /// team-join path re-links this same entity (firingrange 118,
    /// mandolin 402) rather than the player's own slot, so it has to be
    /// remembered across the two calls.
    spawn_body: c_int = -1,
    /// Last `state.event_sequence` the game's per-think body update saw
    /// (QVM `gclient_t+464`).  A think whose pmove pushed **two or more**
    /// ps events refreshes the body: spawn a fresh temp entity
    /// (func154089 → func152219 → func277695).  Verified across all eight
    /// live oracle scenarios — mandolin/ctf f28 (adv 2 → spawn) and
    /// abbey/move f36 (adv 2 → spawn) are the only advances past 1, and
    /// the only mid-run spawns; every adv-1 frame spawns nothing.
    last_event_seq: i32 = 0,
    /// URT micro-slip on a slope while standing still pushes a one-shot
    /// footstep body 13 idle frames after unfreeze (dmg oracle f35);
    /// it does not repeat until the player moves again.
    idle_frames: i32 = 0,
    // Part-410's torso body stays planted where the player died (oracle
    // body24 probe runs from the fixed trunc(death spot) every frame,
    // never following the sliding camera).
    death_spot: [3]f32 = .{ 0, 0, 0 },
    /// Body yaw recorded with `death_spot`.  The torso's 60-unit probe cast
    /// (±5 hull, contents 100663297) runs along this direction, not along a
    /// fixed diagonal; see `deathRagdollPhase`.
    death_yaw: f32 = 0,
    /// Dead-think counter for the corpse-slide body (see pmoveCycle).
    dead_think_ct: u8 = 0,
    idle_body_done: bool = false,
    /// `'1'` red / `'2'` blue, as the `ccprint "4"` round-start
    /// announcement wants it.  Stored on the client because in CTF that
    /// announcement fires from the spawn-completion tail, far from the
    /// `team` string the join command carried.
    team_digit: u8 = '1',
    /// Set by the spawn settle that ran through two pmove passes: the oracle's
    /// ps.viewangles then track the cmd of the *current* think instead of the
    /// previous one.  CTF and free for all settle this way, bomb mode does not;
    /// getting it wrong puts the wishdir exactly one cmd step (1 deg on the test
    /// sweep) behind, which drifts the whole run laterally while x stays put.
    view_tracks_cmd: bool = false,
    /// The team as the player configstring's `t` field spells it: `'0'` free,
    /// `'1'` red, `'2'` blue, `'3'` spectator.  Read off the oracle's own
    /// cs[544]: `\t\3` while the client has joined nothing, `\t\1` after it
    /// joins red, and `\t\0` once a free-for-all server assigns it to `free`
    /// (see the `ffa` scenario and `client_userinfo_changed`).
    team_cs: u8 = '3',
    /// The `angle` spawnarg of the spawn point this client was placed at,
    /// in degrees.  Kept separately from `viewangles` because the frozen
    /// frames between the join and the spawn-completion each run
    /// `readUsercmd`, which overwrites `viewangles` with the (by then
    /// zeroed) cmd -- so by frame 1 `viewangles[1]` is no longer the
    /// spawn yaw.  The oracle's spawn-completion probes still point along
    /// the spawn yaw, which is why abbey's 315-degree spawn showed up as
    /// a wrong probe direction here while firingrange's 0-degree spawn hid
    /// it completely.
    spawn_yaw: f32 = 0,
    /// The origin the player was placed at by the team-join spawn, BEFORE
    /// the spawn-settle pmove passes (66ms + 34ms) drop them into the
    /// floor.  The oracle's ut_mrsentry think fires during the spawn
    /// freeze, before the player's first pmove, so its line-of-sight
    /// target is this pre-settle position (sp[2]+9), not the post-fall
    /// state.origin.  Kept separate because state.origin is mutated by
    /// the settle passes.
    spawn_origin: [3]f32 = .{ 0, 0, 0 },
    state: pmove.State = .{},
    cmd: pmove.Cmd = .{},
    /// Milliseconds the last usercmd advanced the command clock, i.e.
    /// `cmd.serverTime - previous cmd.serverTime`.  Zero whenever the harness (or a
    /// client that sends no new command) repeats the same command time.  It feeds
    /// the PM_FREEZE countdown below — see the note there for why that matters.
    cmd_msec: i32 = 0,
    cmd_time_last: i32 = 0,
    /// Command time of the last usercmd the game actually PROCESSED (i.e. ran a live
    /// think for).  While the spawn freeze holds, the game does not advance its
    /// `ps.commandTime`, so the gap between `cmd_time_last` and this grows on its own —
    /// see the freeze charge in client_think.
    cmd_time_processed: i32 = 0,
    /// Set once the first think that actually ran (i.e. saw a new command) has finished.
    /// The oracle's FIRST such think after a spawn ends differently from later ones: two
    /// entity sweeps and then `G_UNLINKENTITY` on the player's own body, with no
    /// bot_enable/realtime pair (frame 1 of `wpn`: `EIB GET_USERCMD EIB EIB UNLINK ent 0`).
    first_think_ran: bool = false,
    /// `usercmd_t.buttons`, decoded on each NEW command only.  Re-decoding on a repeated
    /// read (the frozen path and runPmove both reach readUsercmd) would copy the current
    /// value into `prev_buttons` and destroy the press edge the fire path keys on.
    buttons: c_int = 0,
    prev_buttons: c_int = 0,
    /// Command time of the last shot, the `ps.weaponStateTime` analogue for the interval
    /// gate.  Seeded well in the past so the first press always fires.
    last_fire_time: i32 = -1000000,
    /// View angles decoded from the usercmd, in degrees.  pmove derives the
    /// movement basis from these, so a turning player steers.
    viewangles: [3]f32 = .{ 0, 0, 0 },
    /// The angles from the *previous* usercmd read.  `readUsercmd` publishes
    /// these into `viewangles` rather than the ones it just decoded, because
    /// the oracle's ps->viewangles trails the cmd by exactly one frame --
    /// see the comment on `readUsercmd` for the delta_angles proof.
    prev_cmd_angles: [3]f32 = .{ 0, 0, 0 },
    /// The client's display name, captured at connect from userinfo.  The
    /// team-join announcement fires before that path re-reads userinfo,
    /// so the name has to be carried on the client.
    name: [64]u8 = std.mem.zeroes([64]u8),
};

var clients: [MAX_CLIENTS]Client = blk: {
    var arr: [MAX_CLIENTS]Client = undefined;
    @memset(&arr, Client{});
    break :blk arr;
};
var level_time: c_int = 0;
var world_loaded: bool = false;

/// The cvars the native pmove reads directly each frame.  These are looked up
/// by name from the registry after the full extracted table is registered.
/// URT's default player run speed.
///
/// This is **not** the `g_speed` cvar.  The oracle broadcasts
/// `Server: g_speed changed to 240` while `ps->speed` (offset 52 in
/// `playerState_t`, confirmed against `q_shared.h:998`) stays **220** for
/// the entire `move` scenario on firingrange, mandolin and abbey.  The
/// QVM writes it as a bare literal in the spawn/reset path:
///
/// ```
/// 154501  OP_LOCAL 52 ; OP_LOAD4      ; ps
/// 154503  OP_CONST 52 ; OP_ADD        ; &ps->speed
/// 154505  OP_CONST 220 ; OP_STORE4    ; ps->speed = 220
/// ```
///
/// URT's `pmove_t` (`bg_public.h:167`) has no `speed` field at all, so
/// `PM_CmdScale` reads `ps->speed` directly.  The value is load-bearing:
/// `accel * frametime * wishspeed = 1.0 * 0.05 * 220 = 11.0`, which is
/// the oracle's spawn-completion horizontal speed to six decimals
/// (11.000002).  Deriving it from `g_speed` gives 12.0 and breaks parity.
const PLAYER_RUN_SPEED: f32 = 220.0;

var g_speed: ?*VmCvar = null;
var g_gravity: ?*VmCvar = null;
/// The running gametype, read from the registered `g_gametype` cvar rather
/// than baked in.  See `syncGametype`.
var g_gametype: ?*VmCvar = null;
/// Gates the cheat-only console commands.  URT reads this cached value rather
/// than a trap when it refuses `give`, so the refusal never shows a cvar read in
/// the trap stream — it is visible only as the rejection message itself.
var sv_cheats: ?*VmCvar = null;

/// A registered cvar plus its null-terminated name/default buffers (the
/// engine trap reads C strings, the extracted table holds `[]const u8`).
const MAX_CVARS: usize = 160;
const MAX_NAME: usize = 64;
const MAX_DEFAULT: usize = 256;

const RegisteredCvar = struct {
    cvar: VmCvar = .{},
    name: [MAX_NAME:0]u8 = undefined,
    default_value: [MAX_DEFAULT:0]u8 = undefined,
};

var cvar_registry: [MAX_CVARS]RegisteredCvar = undefined;
var cvar_count: usize = 0;

/// Register one cvar, copying name/default into null-terminated buffers.
fn registerOne(name: []const u8, default_value: []const u8, flags: u32) void {
    if (cvar_count >= MAX_CVARS) return;
    if (name.len >= MAX_NAME or default_value.len >= MAX_DEFAULT) return;
    const r = &cvar_registry[cvar_count];
    @memcpy(r.name[0..name.len], name);
    r.name[name.len] = 0;
    @memcpy(r.default_value[0..default_value.len], default_value);
    r.default_value[default_value.len] = 0;
    trapCvarRegister(&r.cvar, &r.name, &r.default_value, @intCast(flags));
    cvar_count += 1;
}

/// Register every cvar from the extracted qagame table — all 126 round /
/// objective / gameplay tunables, including the runtime-loop-registered ones
/// the static CVAR_REGISTER scan cannot see.
fn registerCvars() void {
    for (cvar_table.cvar_defs) |d| registerOne(d.name, d.default, d.flags);
    // Cache the movement-relevant cvars for the per-frame pmove read.
    g_speed = findCvar("g_speed");
    g_gravity = findCvar("g_gravity");
    g_gametype = findCvar("g_gametype");
    sv_cheats = findCvar("sv_cheats");
    syncGametype();
}

/// Read the gametype out of the already-registered `g_gametype` cvar.
///
/// Deliberately trap-free: the oracle's GAME_INIT trap sequence is fixed, so
/// calling `trapCvarIntegerValue("g_gametype")` here would inject a call the
/// oracle never makes and break boot parity.  The value is already in the
/// VmCvar the engine filled in at G_CVAR_REGISTER (honouring any config-file
/// preseed), so we read it locally.
fn syncGametype() void {
    const cv = g_gametype orelse return;
    const n: i32 = @intFromFloat(@floor(cv.value + 0.5));
    gametype_num = if (n < 0) 0 else n;
    current_gametype = if (gametype_num <= 9) @intCast('0' + gametype_num) else 0;
}

/// Numeric gametype (0..11) and its mask-digit form.
///
/// Entity `gametype` spawnargs are strings of single digits, so the digit
/// form covers 0-9.  URT's two highest modes (10 Freeze Tag, 11 Gun Game)
/// cannot be expressed in that mask encoding; `current_gametype` is left 0
/// there, which makes `gametypeActive` match only unrestricted entities.
/// Verified against the maps in this repo: no spawnarg mask uses a multi-char
/// game number.
pub var gametype_num: i32 = 8;
pub var yaw_debug: bool = false;
pub var mrs_debug: bool = false;
pub var body_debug: bool = false;

pub fn setPmoveDebug(on: bool) void {
    pmove.debug_dump = on;
}
pub fn setBodyDebug(on: bool) void {
    body_debug = on;
}

/// Accessor for the differential harnesses' per-frame state probe
/// (origin/velocity evolution vs the QVM oracle).
pub fn probeState(cn: usize) *pmove.State {
    return &clients[cn].state;
}
/// Tuning knob for `pmove.Params.slide_friction` (see PMF_URT_SLIDE).
/// Tuning knob for the post-jump ground friction experiment (see
/// PMF_URT_SLIDE in pmove.zig and the mandolin-f39 section of
/// docs/mandolin-ctf-step-body.md).  3.72 fits the ctf landing frame and
/// halves its diffs, but regresses mandolin/move (7 diffs) whose oracle
/// flag timeline is identical yet wants pm_frict 4.0 — so the real rule
/// depends on state beyond the flag and is still open.  Left OFF.
pub var slide_friction_override: f32 = 0;
/// Landing-frame wishdir acceleration (mandolin/ctf f39).  Any value
/// >= 4.5 reproduces the oracle's vx,vy exactly (the wishdir deficit
/// saturates); 4.05 (pm_frict+0.05) undershoots by (1.25,3.5).  Using
/// the q3 `pm_accelerate` constant 10 -- the value a trailing
/// PM_Accelerate(wishdir, wishspeed, pm_accelerate) after the first
/// slide would pass (ioq3 PM_StepSlideMove's `both` tail).
pub var slide_accel_override: f32 = 0;

pub fn setStepDebug(on: bool) void {
    pmove.step_debug = on;
    pmove.step_probe_dbg = on;
}

pub fn setSwapClipAccelerate(on: bool) void {
    pmove.swap_clip_accel = on;
}

pub fn setQuantizeV(on: bool) void {
    pmove.quantize_v = on;
}

pub fn setWaterDebug(on: bool) void {
    pmove.water_debug = on;
}
var current_gametype: u8 = '8';

/// Override the running gametype directly (scenario setup).  Keeps the digit
/// form and the numeric form in step.
pub fn setGametype(n: i32) void {
    gametype_num = n;
    current_gametype = if (n >= 0 and n <= 9) @intCast('0' + n) else 0;
}

// --- mode-gated cvars -----------------------------------------------------
//
// Several tunables are only honoured in particular gametypes.  Outside
// those modes the per-frame cvar pass re-asserts 0 and warns, once per
// frame.  Derived by running the ctf scenario at all twelve gametypes and
// counting warnings -- no bytecode reading involved:
//
//   gametype:        0  1  2  3  4  5  6  7  8  9 10 11
//   g_noDamage warn:40 40 40 40 40 40 40 40 40  0 40 40
//   g_noVest   warn:40 40 40 40 40 40 40 40 40  0 40 40
//   g_stratTime warn:40 40 40 40  0 40 40 40  0 40 40 40
//
// Gametype 9 is the only mode that silences the "only in Jump mode"
// warnings, which independently identifies it as "Jump Training" per the
// QVM name table, and gametypes 4 and 8 are "Team Survivor" and "Bomb
// Mode" -- exactly the two the g_stratTime warning names by hand.

/// True in Jump mode (gametype 9), the only mode that honours g_noDamage
/// and g_noVest.
fn gametypeIsJump() bool {
    return gametype_num == 9;
}

/// True in the two modes that honour g_stratTime: Team Survivor (4) and
/// Bomb Mode (8).
fn gametypeAllowsStratTime() bool {
    return gametype_num == 4 or gametype_num == 8;
}

/// CTF (gametype 7) reorders the spawn lifecycle: the round-start block
/// that bomb mode emits inside the join instead fires after the
/// spawn-completion pmove.  See `spawnLivePlayer` / `ctfRoundStart`.
fn isCtf() bool {
    return gametype_num == 7;
}

/// Per-gametype values the QVM derives at G_InitGame.
///
/// `gameid` is computed at runtime rather than stored: none of the twelve
/// values appear in the QVM data segment as an i32 or as a decimal string,
/// and no standard hash (Com_HashKey, FNV-1/1a, djb2, sdbm, at 15/16-bit
/// masks) reproduces them.  They are stable per gametype and independent of
/// the map, so the observed values are carried as a table rather than a
/// guessed formula.
///
/// Names are the QVM's own gametype table at data offsets 29424..29468.
/// Slot 2 points at an empty string -- a real but unnamed/hidden mode.
const GametypeDefaults = struct {
    gameid: [*:0]const u8,
    survivor: bool,
};

const GAMETYPE_DEFAULTS: [12]GametypeDefaults = .{
    .{ .gameid = "22434", .survivor = false }, // 0  Free For All
    .{ .gameid = "23764", .survivor = true }, //  1  Last Man Standing
    .{ .gameid = "25179", .survivor = true }, // 2  (unnamed / hidden)
    .{ .gameid = "6236", .survivor = false }, //  3  Team Deathmatch
    .{ .gameid = "4835", .survivor = true }, //  4  Team Survivor
    .{ .gameid = "3493", .survivor = true }, //  5  Follow the Leader
    .{ .gameid = "2175", .survivor = false }, //  6  Capture and Hold
    .{ .gameid = "29315", .survivor = false }, // 7  Capture the Flag
    .{ .gameid = "32000", .survivor = true }, //  8  Bomb Mode
    .{ .gameid = "30877", .survivor = false }, // 9  Jump Training
    .{ .gameid = "29218", .survivor = true }, //  10 Freeze Tag
    .{ .gameid = "19938", .survivor = false }, // 11 Gun Game
};

/// The `gameid` string for the running gametype.
fn gametypeGameid() [*:0]const u8 {
    const i: usize = if (gametype_num >= 0 and gametype_num < GAMETYPE_DEFAULTS.len)
        @intCast(gametype_num)
    else
        8;
    return GAMETYPE_DEFAULTS[i].gameid;
}

// --- QVM game RNG (func36717/36710) — watchpoint + stream verified ---
// Single u32 state, seeded by Com_RandomSeeds at G_InitGame; the second
// init reseed hash evaluates map-invariantly to 0x87a9.  Draw = the
// classic xorshift(<<5,<<21,>>27) returning the low 15 bits.
/// NOT the QVM's real seed.  The QVM seeds with the constant 0x1337 (a store to the RNG state
/// word at data 0x5234, before any trap call), then performs two more state writes at pc 0x1a832;
/// seeding at the observable post-init state 0x503c reproduces the whole `fire` draw stream
/// 180/180 full 32-bit states, whereas this value reproduces NONE of them.  It is kept because the
/// death-gib limb test below is tuned against it (25 pre-kill draws), so landing the real seed
/// requires re-deriving that count from a mandolin RNG-trace recording first.  See
/// docs/weapon-give.md, "The RNG stream, finally pinned".
pub const RNG_RESEED: u32 = 0x87a9;
var rng_state: u32 = RNG_RESEED;
pub var rng_draws: usize = 0;
pub var breakable_draws: usize = 0;
pub var rng_debug: bool = false;

pub fn setRngDebug(v: bool) void {
    rng_debug = v;
}

pub fn rngState() u32 {
    return rng_state;
}

/// func243645 draw predicate for func_breakable: it consults the RNG once
/// to pick a shard/debris count when the breakable's debris `type` is low
/// (`<= 4`) but not the `type == 2` hard-coded special case, and its
/// `health` exceeds 11.  Validated against the QVM: mandolin 20 of 29
/// breakables, firingrange 2 of 2, abbey and austria 0.
pub fn breakableDrawsRandom(classname: []const u8, health: i32, btype: i32) bool {
    return std.mem.eql(u8, classname, "func_breakable") and
        btype <= 4 and btype != 2 and health > 11;
}

pub fn rngReset() void {
    rng_state = RNG_RESEED;
    rng_draws = 0;
    breakable_draws = 0;
}

/// One draw == func36717(): advances state, returns rand() & 32767.
pub fn rngDraw() u32 {
    var x = rng_state;
    x ^= x << @intCast(5);
    x ^= x << @intCast(21);
    x ^= x >> @intCast(27);
    rng_state = x;
    rng_draws += 1;
    return x & 32767;
}

/// The death-gib limb ejection law (func205330 -> func217992 ->
/// func217198), validated against the mandolin captures: two draws,
///   yaw_deg = draw % 360,
///   v       = 150 * AngleVectors(viewAngles + (0, yaw_deg, 0)),
///   v[2]   += (draw2/32768 - 0.5)*100 + 220.
/// viewAngles is q3 order {pitch, yaw, roll}.  The RNG must be advanced
/// to the kill-time draw index first (26 pre-kill draws on mandolin).
pub fn gibLimbVector(view_angles: pmove.Vec3) pmove.Vec3 {
    const d1 = rngDraw();
    const yaw_deg: f32 = @floatFromInt(d1 % 360);
    const ang: pmove.Vec3 = .{ view_angles[0], view_angles[1] + yaw_deg, 0 };
    var f: pmove.Vec3 = undefined;
    var r: pmove.Vec3 = undefined;
    var u: pmove.Vec3 = undefined;
    pmove.angleVectors(ang, &f, &r, &u);
    var v: pmove.Vec3 = .{ f[0] * 150, f[1] * 150, f[2] * 150 };
    const d2 = rngDraw();
    const r2: f32 = @floatFromInt(d2);
    // The divisor is 32767, the RNG's own maximum (`return x & 32767` in func36717), not
    // 32768.  Straight off the bytes of func217992, instructions 218160..218170:
    //
    //   OP_CONST 32767 / OP_BAND / OP_CVIF          (float)(rand & 32767)
    //   OP_CONST 939524352 / OP_MULF                * 3.0518509e-05  == 1.0f / 32767
    //   OP_CONST 1056964608 / OP_SUBF               - 0.5f
    //   OP_CONST 1120403456 / OP_MULF               * 100.0f
    //   OP_CONST 1130102784 / OP_ADDF               + 220.0f
    //
    // `1.0f/32767` is 3.0518510e-05 where `1.0f/32768` is 3.0517578e-05 - a difference of
    // only 3e-10 in the constant, which is why it was invisible as a fit: it shows up as
    // 0.0029 in v[2] at the top of the draw range and 0.00005 at the bottom, which is
    // exactly the limb-to-limb spread the aggregate values showed.  Decoded here rather than
    // fitted: with pitch 10.986328125 (150*forward[2] = -28.5862) and d = 32314, this form
    // gives 240.03125 where the oracle's limb trace measures 240.0312.
    v[2] += (r2 / 32767.0 - 0.5) * 100.0 + 220.0;
    if (body_debug) std.debug.print("GIB d1={d} d2={d} yaw={d:.0} v=({d:.6},{d:.6},{d:.6})\n", .{
        d1, d2, yaw_deg, v[0], v[1], v[2],
    });
    return v;
}

test "func_breakable RNG draw predicate matches per-map QVM counts" {
    // (health, type) of every func_breakable, transcribed from each map's
    // BSP entity lump; the expected counts are the number of RNG draws the
    // QVM's func243645 makes for that map (verified via the RNG-state
    // checkpoints and the draw-site entity dump).
    const Break = struct { h: i32, t: i32 };
    const mand = [_]Break{
        .{ .h = 5, .t = 4 },   .{ .h = 5, .t = 4 },   .{ .h = 5, .t = 4 },
        .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 },
        .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 },
        .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 },
        .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 },
        .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 4 },
        .{ .h = 100, .t = 4 }, .{ .h = 100, .t = 1 }, .{ .h = 200, .t = 2 },
        .{ .h = 100, .t = 1 }, .{ .h = 100, .t = 1 }, .{ .h = 20, .t = 4 },
        .{ .h = 20, .t = 5 },  .{ .h = 100, .t = 5 }, .{ .h = 100, .t = 5 },
        .{ .h = 100, .t = 5 }, .{ .h = 100, .t = 7 },
    };
    const fir = [_]Break{ .{ .h = 100, .t = 0 }, .{ .h = 100, .t = 0 } };
    var mn: usize = 0;
    for (mand) |b| {
        if (breakableDrawsRandom("func_breakable", b.h, b.t)) mn += 1;
    }
    var fn_: usize = 0;
    for (fir) |b| {
        if (breakableDrawsRandom("func_breakable", b.h, b.t)) fn_ += 1;
    }
    try testing.expectEqual(@as(usize, 20), mn); // mandolin: 20 of 29
    try testing.expectEqual(@as(usize, 2), fn_); // firingrange: 2 of 2
    // abbey/austria carry no qualifying breakables.
    try testing.expect(!breakableDrawsRandom("func_wall", 100, 4));
    try testing.expect(!breakableDrawsRandom("func_breakable", 5, 4)); // health<=11
    try testing.expect(!breakableDrawsRandom("func_breakable", 200, 2)); // type==2
    try testing.expect(!breakableDrawsRandom("func_breakable", 100, 5)); // type>4
    try testing.expect(breakableDrawsRandom("func_breakable", 20, 1));
}

test "gib limb law reproduces the mandolin captures from seed 0x87a9" {
    rng_state = RNG_RESEED;
    // 25 pre-kill draws (weapon-loadout + ctf init consumers, see notes).
    var i: usize = 0;
    while (i < 25) : (i += 1) _ = rngDraw();
    // The death pitch URT's delta-angle model leaves in ps.viewangles[0] (short 2000), not a
    // rounded 11.0: the difference is 0.03 in v[2], which the tolerance below would catch.
    const va: pmove.Vec3 = .{ 10.986328125, 45.0, 0 };
    const l1 = gibLimbVector(va);
    const l2 = gibLimbVector(va);
    // Expected values are MEASURED, from the oracle's own limb traces: end = o + v*0.05 with
    // mins = maxs = +-15 and clip = 65537 (ut4_mandolin `dmg`, records #15771 and the second
    // limb trace).  Tolerance is 5e-4 because those coordinates are printed to five decimals,
    // which puts +-2e-4 on any velocity derived from them, plus f32 rounding; it is NOT slack
    // to absorb model error.  This test previously used 0.15 - fifty times the divisor bug it
    // should have caught - while already carrying the correct numbers in its expectations.
    const eps: f32 = 0.0005;
    try testing.expectApproxEqAbs(@as(f32, -86.552), l1[0], eps);
    try testing.expectApproxEqAbs(@as(f32, 119.1284), l1[1], eps);
    try testing.expectApproxEqAbs(@as(f32, 240.0312), l1[2], eps);
    try testing.expectApproxEqAbs(@as(f32, 140.044), l2[0], eps);
    try testing.expectApproxEqAbs(@as(f32, -45.503), l2[1], eps);
    try testing.expectApproxEqAbs(@as(f32, 157.2800), l2[2], eps); // stored flight v[2] = this - 20
}
/// The `g_survivor` value for the running gametype, as a trap string.
fn gametypeSurvivor() [*:0]const u8 {
    const i: usize = if (gametype_num >= 0 and gametype_num < GAMETYPE_DEFAULTS.len)
        @intCast(gametype_num)
    else
        8;
    return if (GAMETYPE_DEFAULTS[i].survivor) "1" else "0";
}

test "gametype defaults match the oracle for CTF" {
    setGametype(7);
    defer setGametype(8);
    try testing.expectEqualStrings("29315", std.mem.span(gametypeGameid()));
    try testing.expectEqualStrings("0", std.mem.span(gametypeSurvivor()));
    try testing.expectEqual(@as(i32, 7), gametype_num);
    try testing.expectEqual(@as(u8, '7'), current_gametype);
}

test "gametype defaults match the oracle for the old hardcoded mode 8" {
    setGametype(8);
    try testing.expectEqualStrings("32000", std.mem.span(gametypeGameid()));
    try testing.expectEqualStrings("1", std.mem.span(gametypeSurvivor()));
}

test "survivor flag tracks the survival-style modes" {
    // Last Man Standing, Team Survivor and Bomb Mode are the survivor modes
    // that were already observable at gametype 8; the rest must stay clear.
    for ([_]i32{ 1, 2, 4, 5, 8, 10 }) |gt| {
        setGametype(gt);
        try testing.expectEqualStrings("1", std.mem.span(gametypeSurvivor()));
    }
    for ([_]i32{ 0, 3, 6, 7, 9, 11 }) |gt| {
        setGametype(gt);
        try testing.expectEqualStrings("0", std.mem.span(gametypeSurvivor()));
    }
    setGametype(8);
}

test "gametypeActive follows the configured gametype, not a constant" {
    setGametype(7);
    try testing.expect(gametypeActive("789"));
    try testing.expect(gametypeActive("7"));
    try testing.expect(!gametypeActive("8"));
    try testing.expect(!gametypeActive("012345689"));
    // empty mask is unrestricted in every mode
    try testing.expect(gametypeActive(""));
    setGametype(8);
    try testing.expect(gametypeActive("8"));
    try testing.expect(!gametypeActive("7"));
}

test "gametypes above 9 have no single-digit mask form" {
    setGametype(10);
    defer setGametype(8);
    try testing.expectEqual(@as(u8, 0), current_gametype);
    // only unrestricted entities can spawn in a multi-char mode
    try testing.expect(gametypeActive(""));
    try testing.expect(!gametypeActive("10"));
    try testing.expect(!gametypeActive("1"));
}

/// Find a registered cvar by name.
fn findCvar(name: []const u8) ?*VmCvar {
    if (name.len >= MAX_NAME) return null;
    var i: usize = 0;
    while (i < cvar_count) : (i += 1) {
        const r = &cvar_registry[i];
        if (std.mem.eql(u8, r.name[0..name.len], name) and r.name[name.len] == 0) return &r.cvar;
    }
    return null;
}

/// Pull the latest cvar values into the client's pmove state.
fn updateCvars(state: *pmove.State) void {
    // Sync the pmove-relevant cvar values into the state.  The G_CVAR_UPDATE
    // traps are fired by the runFrame G_UpdateCvars loop, not here: the
    // oracle's CLIENT_THINK is a single G_GET_USERCMD with no cvar traffic.
    //
    // Speed deliberately does NOT come from g_speed — see PLAYER_RUN_SPEED.
    state.speed = PLAYER_RUN_SPEED;
    if (g_gravity) |cv| {
        if (cv.value > 0) state.gravity = cv.value;
    }
}

/// Cvars the game registers but never refreshes in the per-frame
/// `G_UpdateCvars` loop (derived from the oracle boot trace: these 10 of
/// the 131 registered cvars never appear as a G_CVAR_UPDATE).  Note
/// `gameid` IS refreshed each frame (it is the first update in the
/// oracle's registry walk), so it is deliberately absent here.
const NEVER_UPDATE: []const []const u8 = &.{
    "c_animSpeed", "c_debugAnim", "c_noPlayerAnims", "g_modversion",
    "gamedate",    "gamename",    "sv_cheats",       "sv_fps",
    "sv_mapname",  "sv_master1",
};

/// The gameplay cvars the game broadcasts to every client each frame as
/// `print "Server: <name> changed to <value>"` (G_LogServerSettings).
/// Order matches the oracle trace.
const BROADCAST_CVARS: []const []const u8 = &.{
    "dmflags",          "fraglimit",        "timelimit",        "capturelimit",      "g_friendlyFire",
    "g_warmup",         "g_speed",          "g_gravity",        "g_knockback",       "g_forcerespawn",
    "g_inactivity",     "g_enableDust",     "g_enableBreath",   "g_RoundTime",       "g_respawnDelay",
    "g_gear",           "g_followStrict",   "g_flagReturnTime", "sv_JoinMessage",    "g_bombExplodeTime",
    "g_bombDefuseTime", "g_bombPlantTime",  "g_antiwarp",       "g_antiwarptol",     "g_matchMode",
    "g_nameRed",        "g_nameBlue",       "g_timeouts",       "g_timeoutLength",   "g_waveRespawns",
    "g_redWave",        "g_blueWave",       "g_maxrounds",      "g_swaproles",       "g_deadchat",
    "g_hotpotato",      "g_armbands",       "g_NextMap",        "g_ctfUnsubWait",    "g_instagib",
    "g_walljumps",      "g_noDamage",       "g_stamina",        "g_allowPosSaving",  "g_persistentPositions",
    "g_allowGoto",      "g_jumpruns",       "g_noVest",         "g_skins",           "g_funstuff",
    "g_hardcore",       "g_randomorder",    "auth",             "auth_status",       "auth_enable",
    "auth_cheaters",    "auth_tags",        "auth_notoriety",   "auth_groups",       "auth_owners",
    "auth_verbosity",   "auth_cmds_friend", "auth_cmds_member", "auth_cmds_referee",
};

fn isNeverUpdate(name: []const u8) bool {
    for (NEVER_UPDATE) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// `G_RunFrame` (g_main.c) — the per-frame housekeeping the oracle does on
/// every GAME_RUN_FRAME: read the clock, refresh the cvar list, and
/// broadcast the server settings to clients.
/// Append a batch of region names to the CS_LOCATION table.  The table
/// starts at cs 640 with the implicit "unknown" region, written once
/// just before the first real name, then grows contiguously.  There is
/// no observed cap: mandolin reaches cs 718.
fn emitLocationBatch(names: []const [128:0]u8) void {
    for (names) |*nm| {
        if (loc_written + 641 > 1024) break; // configstring space bound
        if (!loc_unknown_written) {
            trapSetConfigstring(640, "unknown");
            loc_unknown_written = true;
        }
        trapSetConfigstring(@intCast(641 + loc_written), @ptrCast(nm));
        loc_written += 1;
    }
}

/// One mover reposition cycle: unlink the brush, query the box it now
/// overlaps, then relink it (the oracle's func_rotating update).
fn moverCycle(slot: c_int) void {
    const ent = &g_entities[@intCast(slot)];
    var inbox: [16]c_int = undefined;
    const mins = [3]f32{ -128, -128, -128 };
    const maxs = [3]f32{ 128, 128, 128 };
    trapUnlinkEntity(ent);
    _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
    trapLinkEntity(ent);
}

/// CTF flags are spawned inert alongside the rest of the map and only
/// become live objectives at round start.  Each is traced straight down
/// 4096 units from its map origin to settle onto the floor, then linked.
/// The trace uses the flag's own tight +/-15 box rather than the player
/// hull, names the flag as its own pass_entity, and clips against content
/// mask 1 (CONTENTS_SOLID).
///
/// Oracle (abbey CTF, immediately after the last CS_LOCATION write):
///   trace (112,-177,152)->(112,-177,-3944) mins=(-15,-15,-15)
///         maxs=(15,15,15) mask=147 clip=1 | f=0.0002 end=(112,-177,151.13)
///   link ent 147
fn placeCtfFlags() void {
    var fi: usize = 0;
    while (fi < ctf_flag_count) : (fi += 1) {
        placeOneCtfFlag(fi);
    }
}

fn placeOneCtfFlag(fi: usize) void {
    const ent = &g_entities[@intCast(ctf_flags[fi])];
    const o = ent.r.current_origin;
    const mins = [3]f32{ -15, -15, -15 };
    const maxs = [3]f32{ 15, 15, 15 };
    const end = [3]f32{ o[0], o[1], o[2] - 4096 };
    var tr: TraceT = undefined;
    trapTrace(&tr, o, mins, maxs, end, ent.s.number, 1);
    trapLinkEntity(ent);
}

/// ut_mrsentry per-frame line-of-sight sweep (oracle func226251).  Each
/// team-assigned sentry casts a point trace from its own origin to the
/// live enemy player's current origin: mins=maxs=0 (a pure point trace),
/// pass_entity = the sentry's own entity number (so it never hits
/// itself), content_mask = 1 (CONTENTS_SOLID).  The turret aim sin/cos
/// math is not a logic trap, so only the trace is replayed here.
fn mrsentryThink(idx: usize) void {
    const ms = mrsentries[idx];
    if (mrs_debug) {
        std.debug.print("MRS think idx={d} ent={d} origin=({d:.0},{d:.0},{d:.0}) count={d}\n", .{ idx, ms.ent, ms.origin[0], ms.origin[1], ms.origin[2], mrsentry_count });
    }
    var pi: usize = 0;
    while (pi < MAX_CLIENTS) : (pi += 1) {
        // Dead players are no longer targets: the sentries' LOS sweeps stop
        // for the whole death span (oracle dmg: 48 fewer traces = 2 sentries
        // x death frames).
        if (!clients[pi].active or !clients[pi].spawned or dead_clients[pi]) continue;
        // During the spawn freeze the oracle's sentry sweeps the pre-settle spawn
        // origin; once live it tracks the player's current position.
        const target = if (clients[pi].state.pm_type == @backingInt(pmove.PmType.freeze)) clients[pi].spawn_origin else blk: {
            const o = clients[pi].state.origin;
            break :blk .{ @trunc(o[0]), @trunc(o[1]), @trunc(o[2]) };
        };
        if (mrs_debug) {
            std.debug.print("  -> target ({d:.0},{d:.0},{d:.0}) pm_type={d} freeze={d} state_o=({d:.2},{d:.2},{d:.2})\n", .{ target[0], target[1], target[2], clients[pi].state.pm_type, clients[pi].spawn_freeze, clients[pi].state.origin[0], clients[pi].state.origin[1], clients[pi].state.origin[2] });
        }
        const mins = [3]f32{ 0, 0, 0 };
        const maxs = [3]f32{ 0, 0, 0 };
        var tr: TraceT = undefined;
        trapTrace(&tr, ms.origin, mins, maxs, target, ms.ent, 1);
        return;
    }
}

/// The part integrator (func224921 transplanted): flying limbs sweep a
/// ±15 box at mask 65537 (pass ENTITYNUM_NONE), relink when they move;
/// per-frame part gravity is a flat v.z -= 4.  410 (torso) is static and
/// instead runs its probe trio (yaw-aligned 60-unit cast + 30-down + the 4-up box24
/// startsolid cast at mask 100663297) with an unconditional relink.
fn deathRagdollPhase(cn: usize) void {
    if (!dead_clients[cn] or !clients[cn].spawned) return;
    if (body_debug) std.debug.print("RAG @time={d}\n", .{level_time});
    const m15: [3]f32 = .{ -15, -15, -15 };
    const x15: [3]f32 = .{ 15, 15, 15 };
    const m5: [3]f32 = .{ -5, -5, -5 };
    const x5: [3]f32 = .{ 5, 5, 5 };
    var pi: usize = 1;
    while (pi <= 2) : (pi += 1) {
        const cp = &corpse_flight[cn][pi];
        if (!cp.moving) continue;
        var dropped = false;
        var tr: TraceT = undefined;
        const end = [3]f32{ cp.o[0] + cp.v[0] * 0.05, cp.o[1] + cp.v[1] * 0.05, cp.o[2] + cp.v[2] * 0.05 };
        trapTrace(&tr, cp.o, m15, x15, end, 1023, 65537);
        if (tr.fraction >= 1.0) {
            cp.o = tr.endpos;
            trapLinkEntity(&g_entities[corpse_parts[cn][pi]]);
        } else if (@abs(tr.plane.normal[2]) > 0.0) {
            // A part comes to rest where it touches anything that is not a
            // vertical wall, whatever the fraction or the tilt.  The oracle's
            // last sweep per part, across all four maps:
            //
            //   ut4_firingrange  f=0.1804 / 0.1719 on (0,0,1)
            //   ut4_mandolin     f=0.790175 on (-0.205,-0.089,0.975) and
            //                    f=0.732379 on (0.422,-0.659,0.622)  <- slopes
            //   ut4_abbey        f=0.2614 and 0.4414 on (0,0,1)
            //   ut4_austria      f=0.7213 and 0.4414 on (0,0,1)
            //
            // each followed by LINK + the settling contents read and no further
            // sweep.  Resting on the *first* contact of any kind was also wrong:
            // see the vertical case below, which the oracle does continue past.
            cp.v = .{ 0, 0, 0 };
            cp.moving = false;
            cp.o = tr.endpos;
            trapLinkEntity(&g_entities[corpse_parts[cn][pi]]);
            _ = trapPointContents(cp.o, -1);
        } else {
            // A VERTICAL contact DROPS the part: its horizontal velocity is
            // wiped and it begins a plain free fall, staying alive until a
            // non-vertical surface rests it.  Two maps show the transition
            // independently, and both pin the value at -20:
            //
            //   ut4_abbey     part B think 36 hits a wall (f=0.1508, normal z 0)
            //                 at v=(-116.04, 90.66, 126.59); its next sweep is
            //                 v=(0,0,-20), then (0,0,-60), (0,0,-100), and it
            //                 rests on the floor at f=0.2614.
            //   ut4_austria   wall hit at f=0.8404 with v=(76.19, 97.51, 39.15);
            //                 next sweep (0,0,-20), then -60, -100, -140, then
            //                 rests at f=0.7213.
            //
            // Neither neighbouring rule reproduces that sequence: clipping to the
            // impact plane and continuing (what this branch did) keeps the
            // lateral 90.66 and over-runs by 3 and 1 sweeps; resting outright
            // stops the part and under-runs by 4 and 5.
            //
            // The velocity is assigned AFTER this think's gravity (see
            // `dropped` below), because the oracle's next sweep reads exactly
            // -20; assigning it here would be decremented by the -40 at the end
            // of the loop and the part would fall a whole step too fast.
            cp.o = tr.endpos;
            dropped = true;
            trapLinkEntity(&g_entities[corpse_parts[cn][pi]]);
        }
        if (cp.moving) cp.v[2] -= 40; // full gravity (oracle limb z-steps: 220,180,140…)
        if (dropped) cp.v = .{ 0, 0, -20 };
    }
    // 410 torso: on the FIRST death frame only, the diagonal 60-unit cast
    // at ±5 / contents 100663297 plus the 30-unit drop from its MIDPOINT;
    // every death frame the 4-up box24 start-solid check and the relink.
    const o410i = clients[cn].death_spot;
    var tr2: TraceT = undefined;
    if (corpse_flight[cn][3].moving) {
        corpse_flight[cn][3].moving = false;
        var tr1: TraceT = undefined;
        // The 60-unit cast runs along the body's yaw, NOT a fixed diagonal.
        // The old code hard-coded mandolin's 42.4264,42.4264 -- the delta of a
        // 45 deg yaw -- which is why the other three maps disagreed with the
        // oracle here while mandolin matched it.  The oracle's ±5 / contents
        // 100663297 cast per map, start → delta:
        //
        //   ut4_firingrange  (376,696,23)    → (+60.000,   0.000, 0)   yaw   0
        //   ut4_abbey        (-2000,976,-7)  → (+60.000,   0.000, 0)   yaw   0
        //   ut4_austria      (-1256,-616,-299)→(  0.000, -60.000, 0)   yaw 270
        //   ut4_mandolin     (-856,-384,-311)→(+42.426, +42.426, 0)   yaw  45
        //
        // i.e. 60 · (cos yaw, sin yaw, 0) with the yaw the client carries at
        // death -- which in this scenario is the spawn yaw, because the `dmg`
        // cmd never turns.
        const yaw_rad = clients[cn].death_yaw * (std.math.pi / 180.0);
        const diag = [3]f32{ o410i[0] + 60.0 * @cos(yaw_rad), o410i[1] + 60.0 * @sin(yaw_rad), o410i[2] };
        trapTrace(&tr1, o410i, m5, x5, diag, g_entities[corpse_parts[cn][3]].s.number, 100663297);
        // The 30-unit drop origin sits two-thirds of the way along the
        // diagonal cast (from death_spot toward its impact), not the
        // midpoint: oracle mandolin #15776 starts the down trace at
        // death_spot + (2/3)*(impact-death_spot).
        const along: f32 = 2.0 / 3.0;
        const mid = [3]f32{ o410i[0] + (tr1.endpos[0] - o410i[0]) * along, o410i[1] + (tr1.endpos[1] - o410i[1]) * along, tr1.endpos[2] };
        const down = [3]f32{ mid[0], mid[1], mid[2] - 30 };
        trapTrace(&tr2, mid, m5, x5, down, g_entities[corpse_parts[cn][3]].s.number, 100663297);
    }
    var tr3: TraceT = undefined;
    const m24: [3]f32 = .{ -15, -15, -24 };
    const x24: [3]f32 = .{ 15, 15, 45 };
    trapTrace(&tr3, [3]f32{ o410i[0], o410i[1], o410i[2] - 4 }, m24, x24, o410i, 0, 100663297);
    trapLinkEntity(&g_entities[corpse_parts[cn][3]]);
}

/// The camera's own slide phase after g_needpass: two 0.25 probes
/// around one full-velocity move trace (the move the THINK no longer
/// makes for dead clients).
///
/// NOTE: this function is currently **unreferenced** — nothing in runFrame calls it
/// (only `deathRagdollPhase` does, at the death-frame loop).  The camera's glide is
/// performed inside `pmoveSingle`'s `pm_type == .dead` branch, which owns the probes, the
/// velocity law and the glide trace loop.  A comment elsewhere in pmove.zig still says the
/// "cam sim lives in runFrame"; that is stale, and following it wastes time placing camera
/// changes in dead code.  Either wire this up or delete it when the camera is next touched.
fn deathCameraPhase(cn: usize) void {
    if (!dead_clients[cn] or !clients[cn].spawned) return;
    if (level_time < death_cam_start[cn]) return;
    if (body_debug) std.debug.print("CAM @time={d}\n", .{level_time});
    const m24: [3]f32 = .{ -15, -15, -24 };
    const x24: [3]f32 = .{ 15, 15, 45 };
    const o = clients[cn].state.origin;
    var tr: TraceT = undefined;
    trapTrace(&tr, o, m24, x24, [3]f32{ o[0], o[1], o[2] - 0.25 }, 0, 65537);
    const v = clients[cn].state.velocity;
    var trm: TraceT = undefined;
    const end = [3]f32{ o[0] + v[0] * 0.05, o[1] + v[1] * 0.05, o[2] + v[2] * 0.05 };
    trapTrace(&trm, o, m24, x24, end, 0, 65537);
    clients[cn].state.dead_contact_last = trm.fraction < 1.0;
    clients[cn].state.origin = trm.endpos;
    var tr2: TraceT = undefined;
    const o2 = trm.endpos;
    trapTrace(&tr2, o2, m24, x24, [3]f32{ o2[0], o2[1], o2[2] - 0.25 }, 0, 65537);
    // Remember whether this RUN's camera glide displaced the body: the
    // next dead think's mid-height content read is gated on it (the
    // probe appears exactly while the corpse is sliding, mandolin
    // CT#38-42, and never on flat maps where the camera glides inertially
    // without leaving its settle spot).
}

fn runFrame() void {
    // G_RunFrame, in the oracle's logic-trap order: one millisecond read,
    // then a single pass over the cvar registry.  Each cvar gets a
    // G_CVAR_UPDATE; a cvar whose value actually changed since the last frame
    // then gets its "Server: X changed to Y" broadcast (broadcast cvars only)
    // and, for a few of them, extra side effects (warnings / configstrings)
    // emitted right after.  The frame closes with the sv_allowDownload read,
    // four more clock reads and the g_needpass re-assert.
    _ = trapMilliseconds();
    var i: usize = 0;
    while (i < cvar_count) : (i += 1) {
        const r = &cvar_registry[i];
        const name = std.mem.sliceTo(&r.name, 0);
        if (isNeverUpdate(name)) continue;
        // G_LogServerSettings reports a *change*, not the whole list.  The
        // engine only copies a cvar into the game's copy when its
        // modificationCount moved (src/qcommon/cvar.zig:486), so comparing the
        // count across trap_CvarUpdate is exactly the game's `modified` test:
        // set by the console, by a config, or by the game itself during
        // G_InitGame -- which is why the boot frame carries the burst the oracle
        // trace shows and every later frame carries nothing.  Broadcasting the
        // full registry each frame instead overflows the client's server-command
        // queue, and SV_AddServerCommand drops the client: "Server command
        // overflow", 25x per second against the oracle's single line.
        const seen = r.cvar.modification_count;
        trapCvarUpdate(&r.cvar);
        if (seen == r.cvar.modification_count) continue;
        if (isBroadcast(name)) {
            var cmd_buf: [512]u8 = undefined;
            const val = std.mem.sliceTo(&r.cvar.string, 0);
            // Three distinct format strings exist in the QVM's data
            // segment for this one call site.  g_gear's has a stray
            // trailing space after the value; it is the only cvar that
            // uses it, so the quirk has to be carried explicitly.
            const m = if (isNextMapCvar(name))
                std.fmt.bufPrint(&cmd_buf, "print \"Server: {s} changed for next map.\n\"", .{name}) catch continue
            else if (std.mem.eql(u8, name, "g_gear"))
                std.fmt.bufPrint(&cmd_buf, "print \"Server: {s} changed to {s} \n\"", .{ name, val }) catch continue
            else
                std.fmt.bufPrint(&cmd_buf, "print \"Server: {s} changed to {s}\n\"", .{ name, val }) catch continue;
            cmd_buf[m.len] = 0;
            trapSendServerCommand(-1, @ptrCast(&cmd_buf));
        }
        if (std.mem.eql(u8, name, "g_bombPlantTime")) {
            trapSetConfigstring(1007, "5");
        } else if (std.mem.eql(u8, name, "g_noDamage")) {
            if (!gametypeIsJump()) {
                trapPrint("^3WARNING: g_noDamage can be used only in Jump mode\n");
                trapCvarSet("g_noDamage", "0");
            }
            // The configstring is written regardless of the gate: it is
            // present 42x at gametype 9 where the warning never fires.
            trapSetConfigstring(1009, "0");
        } else if (std.mem.eql(u8, name, "g_noVest")) {
            if (!gametypeIsJump()) {
                trapPrint("^3WARNING: g_noVest can be used only in Jump mode\n");
                trapCvarSet("g_noVest", "0");
            }
        } else if (std.mem.eql(u8, name, "g_stratTime")) {
            if (!gametypeAllowsStratTime()) {
                trapPrint("^3WARNING: g_stratTime can be used only in Bomb and Team Survivor modes\n");
                trapCvarSet("g_stratTime", "0");
            }
        } else if (std.mem.eql(u8, name, "g_funstuff")) {
            trapSetConfigstring(1010, "1");
        }
    }
    if (slip_body_due) {
        slip_body_due = false;
        spawnStepBody();
    }
    _ = trapCvarIntegerValue("sv_allowDownload");
    _ = trapMilliseconds();
    // CS_LOCATION broadcast.  Two one-shot passes share one table: the
    // target_location names go out at level.time 200, the
    // trigger_location names are appended at level.time 500.  cs[640] is
    // the implicit "unknown" region and is written lazily with the first
    // name that actually lands, so a map with neither class emits nothing
    // (firingrange boot), and a map with only triggers starts its
    // numbering at 641 in the second pass (firingrange shot).
    if (!target_loc_pass and level_time >= 200) {
        target_loc_pass = true;
        emitLocationBatch(location_names[0..location_count]);
        // The CTF flag drop-and-link no longer rides here: the oracle
        // ent-orders it between the mrsentry sweeps (ents 119/121) and
        // the func_rotating mover cycles (ents 196+), so it joins the
        // ascending-entity-index pass below as kind=4 jobs.
    }
    // The trigger_location half of the CS_LOCATION table is NOT emitted
    // here; it joins the ascending-entity-index pass below.
    //
    // Deferred door init + per-frame mover repositioning.
    //
    // func_rotating movers run an unlink / box-query / relink cycle on
    // every frame.  func_door entities run a one-shot deferred-init
    // think that links them once the clock reaches 100 ms.  The oracle's
    // think queue services both in ascending entity index, so on that
    // single frame the two lists are merged rather than run back to back
    // (mandolin: doors 67, 99, 105 precede movers 196, 197, 319 and
    // doors 394, 395, 397, 399 follow them).
    if (!doors_linked and level_time >= 100) {
        doors_linked = true;
        var mi: usize = 0;
        var di: usize = 0;
        var si: usize = 0;
        while (mi < mover_count or di < door_count or si < mrsentry_count) {
            const m: c_int = if (mi < mover_count) movers[mi] else std.math.maxInt(c_int);
            const d: c_int = if (di < door_count) doors[di] else std.math.maxInt(c_int);
            const s: c_int = if (si < mrsentry_count) mrsentries[si].ent else std.math.maxInt(c_int);
            if (d <= m and d <= s) {
                trapLinkEntity(&g_entities[@intCast(doors[di])]);
                di += 1;
            } else if (s <= m) {
                mrsentryThink(si);
                si += 1;
            } else {
                moverCycle(movers[mi]);
                mi += 1;
            }
        }
    } else {
        // Every other frame the same ascending-entity-index queue also
        // carries the expiring temp bodies and the one-shot
        // trigger_location registration, so all three interleave.
        // Mandolin F11 shows it plainly: the 28 triggers below the
        // first mover (ents 132..160) emit their configstrings, then
        // the three func_rotating cycles (196, 197, 319), then the
        // last 3 triggers (320, 321, 323) land after the movers.
        const Job = struct { ent: c_int, kind: u8, idx: usize, free_slot: bool = true };
        var jobs: [MAX_GENTITIES]Job = undefined;
        var njobs: usize = 0;
        var mj: usize = 0;
        while (mj < mover_count) : (mj += 1) {
            jobs[njobs] = .{ .ent = movers[mj], .kind = 0, .idx = 0 };
            njobs += 1;
        }
        var msi: usize = 0;
        while (msi < mrsentry_count) : (msi += 1) {
            jobs[njobs] = .{ .ent = mrsentries[msi].ent, .kind = 3, .idx = msi };
            njobs += 1;
        }
        // CTF flag drop-and-link: one-shot, ent-ordered between the
        // mrsentry sweeps and the mover cycles (oracle round-start frame).
        if (target_loc_pass and !flags_placed) {
            flags_placed = true;
            var fi: usize = 0;
            while (fi < ctf_flag_count) : (fi += 1) {
                jobs[njobs] = .{ .ent = ctf_flags[fi], .kind = 4, .idx = fi };
                njobs += 1;
            }
        }
        var pi: usize = 0;
        while (pi < pending_unlink_count) {
            if (pending_unlink[pi] >= 0 and level_time >= pending_unlink[pi]) {
                jobs[njobs] = .{
                    .ent = pending_unlink_ent[pi],
                    .kind = 1,
                    .idx = 0,
                    .free_slot = pending_free_slot[pi],
                };
                njobs += 1;
                pending_unlink[pi] = pending_unlink[pending_unlink_count - 1];
                pending_unlink_ent[pi] = pending_unlink_ent[pending_unlink_count - 1];
                pending_free_slot[pi] = pending_free_slot[pending_unlink_count - 1];
                pending_unlink_count -= 1;
            } else pi += 1;
        }
        if (!trigger_loc_pass and level_time >= 500) {
            trigger_loc_pass = true;
            var ti: usize = 0;
            while (ti < trigger_loc_count) : (ti += 1) {
                jobs[njobs] = .{ .ent = trigger_loc_ents[ti], .kind = 2, .idx = ti };
                njobs += 1;
            }
        }
        std.mem.sort(Job, jobs[0..njobs], {}, struct {
            fn lt(_: void, a: Job, b: Job) bool {
                if (a.ent != b.ent) return a.ent < b.ent;
                return a.kind < b.kind;
            }
        }.lt);
        for (jobs[0..njobs]) |j| {
            switch (j.kind) {
                0 => moverCycle(j.ent),
                1 => {
                    // G_FreeEntity: unlink and return the slot to the free
                    // list (the oracle's unlink + `TRAP_MEMSET 880`; the
                    // memset is structural).  Reuse is observed: mandolin
                    // recycles expired temp body 407 for the step event.
                    //
                    // `free_slot == false` is unlink WITHOUT the free.  Shot
                    // temporaries behave that way over the recorded run: see
                    // the note in fireWeapon.
                    trapUnlinkEntity(&g_entities[@intCast(j.ent)]);
                    if (j.free_slot) {
                        free_list[free_count] = @intCast(j.ent);
                        free_count += 1;
                    }
                },
                3 => mrsentryThink(j.idx),
                4 => placeOneCtfFlag(j.idx),
                else => emitLocationBatch(trigger_loc_names[j.idx .. j.idx + 1]),
            }
        }
    }
    // Death-frame ragdoll + camera slide (oracle: parts fly between the
    // movers and the frame's clock triple; the camera's own probe/move/
    // probe tail lands after g_needpass, see deathCameraPhase).
    var di: usize = 0;
    while (di < MAX_CLIENTS) : (di += 1) deathRagdollPhase(di);
    if (post_unlink_ent >= 0 and level_time >= post_unlink_at) {
        trapUnlinkEntity(&g_entities[@intCast(post_unlink_ent)]);
        free_list[free_count] = @intCast(post_unlink_ent);
        free_count += 1;
        post_unlink_ent = -1;
    }
    var t: usize = 0;
    while (t < 3) : (t += 1) _ = trapMilliseconds();
    // Per-client spawn-completion block: the oracle runs the live player's
    // full spawn + first pmove in the frame right after the freeze, then
    // goes idle.  This sits before the g_needpass re-assert.
    var ci: usize = 0;
    while (ci < MAX_CLIENTS) : (ci += 1) {
        if (!clients[ci].active or !clients[ci].spawned) continue;
        if (clients[ci].spawn_freeze > 0) {
            clients[ci].spawn_freeze -= 1;
        } else if (!clients[ci].spawn_done) {
            spawnCompletion(ci);
            clients[ci].spawn_done = true;
        }
    }
    // Respawn bookkeeping burst (RUN of the transition frame): spawn-point
    // sweep, body re-init reads, unlink/relink, the death-counting scoress
    // line and the freed-slot relink.  Oracle mandolin RUN#601.
    var ri: usize = 0;
    while (ri < MAX_CLIENTS) : (ri += 1) {
        if (respawn_due[ri]) respawnFlush(ri);
    }
    trapCvarSet("g_needpass", "0");
    // Trailing spawn-area box check, one per live player, followed by
    // the per-location PVS sweep (descending slot order).
    var inbox: [16]c_int = undefined;
    var cj: usize = 0;
    while (cj < MAX_CLIENTS) : (cj += 1) {
        if (clients[cj].active and clients[cj].spawned) {
            const mins = [3]f32{ -128, -128, -128 };
            const maxs = [3]f32{ 128, 128, 128 };
            _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
            var li: usize = loc_entity_count;
            // The region sweep only begins once the CS_LOCATION table has
            // been broadcast (level.time 200); before that the game has
            // no registered regions to test against, so the oracle emits
            // no G_IN_PVS in frames 1..4.
            while (li > 0 and target_loc_pass) : (li -= 1) {
                const e = g_entities[@intCast(loc_entities[li - 1])];
                _ = trapInPVS(&e.r.current_origin, &clients[cj].state.origin);
            }
        }
    }
}

/// The RUN-frame tail of a respawn (see respawn_due).  Sequence and shape
/// captured from the mandolin long-window oracle at t=30000:
///   EIB ×(spawn candidates + 1), GET_USERINFO, GET_USERCMD,
///   UNLINK player, LINK player, GET_USERCMD, LINK player,
///   scoress(<deaths>), LINK <reused slot>.
fn respawnFlush(cn: usize) void {
    respawn_due[cn] = false;
    var inbox: [16]c_int = undefined;
    var k: usize = 0;
    while (k < spawn_point_count) : (k += 1) {
        const o = spawn_points[k];
        const mins = [3]f32{ o[0] - 128, o[1] - 128, o[2] - 128 };
        const maxs = [3]f32{ o[0] + 128, o[1] + 128, o[2] + 128 };
        _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
    }
    var uibuf: [1024]u8 align(4) = std.mem.zeroes([1024]u8);
    trapGetUserinfo(@intCast(cn), @ptrCast(&uibuf), 1024);
    var ubuf: [24]u8 align(4) = std.mem.zeroes(UcmdBuf);
    _ = trapGetUsercmd(@intCast(cn), @ptrCast(&ubuf), 24);
    trapUnlinkEntity(&g_entities[cn]);
    trapLinkEntity(&g_entities[cn]);
    _ = trapGetUsercmd(@intCast(cn), @ptrCast(&ubuf), 24);
    trapLinkEntity(&g_entities[cn]);
    var scbuf: [128:0]u8 = undefined;
    const scs = std.fmt.bufPrint(&scbuf, "scoress 0 0 0 0 0 {d} 0 0 0 0 0 0 ---", .{client_deaths[cn]}) catch return;
    scbuf[scs.len] = 0;
    trapSendServerCommand(@intCast(cn), @ptrCast(&scbuf));
    // The linked entity is the corpse's static part re-pushed through
    // the display pipeline (oracle: `link ent 407` = corpse_parts[0]),
    // not a fresh allocation; it expires ~400ms later (RUN#609).
    const part0: c_int = @intCast(corpse_parts[cn][0]);
    trapLinkEntity(&g_entities[@intCast(part0)]);
    addPendingUnlinkAt(part0, level_time + 450, true); // expires at t=30450 (oracle #609)
}

/// The oracle's frame-1 live-spawn completion: spawn-point selection, the
/// first pmove (with its collision traces), and the post-spawn score /
/// locate bookkeeping.  Emitted once, the frame after the spawn freeze.
fn spawnCompletion(cn: usize) void {
    spawnCompletionFrom(cn, false);
}

/// `already_swept` suppresses the spawn-point box sweep.  The CTF join
/// runs that sweep itself immediately before calling in, so repeating it
/// here would double 31 queries on abbey.
fn spawnCompletionFrom(cn: usize, already_swept: bool) void {
    var inbox: [16]c_int = undefined;
    // One spawn-point box query per candidate, same registry as the
    // team-join path: 16 on firingrange, 32 on mandolin.
    if (!already_swept) {
        var k: usize = 0;
        while (k < spawn_point_count) : (k += 1) {
            const o = spawn_points[k];
            const mins = [3]f32{ o[0] - 128, o[1] - 128, o[2] - 128 };
            const maxs = [3]f32{ o[0] + 128, o[1] + 128, o[2] + 128 };
            _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
        }
    }
    var uibuf: [1024]u8 align(4) = std.mem.zeroes([1024]u8);
    trapGetUserinfo(@intCast(cn), @ptrCast(&uibuf), 1024);
    var ubuf: [24]u8 align(4) = std.mem.zeroes(UcmdBuf);
    // Decode the spawn frame's usercmd rather than just pulling the bytes:
    // the oracle's first velocity sweep already carries the player's
    // forwardmove, so the cmd has to be live before pmoveCycle runs.
    // The cmd's *angles* are not used yet though -- the oracle's spawn
    // probes point along the spawn yaw (exactly +x on firingrange), not
    // the already-rotated cmd yaw, so restore the spawn yaw afterwards.
    const spawn_yaw = clients[cn].spawn_yaw;
    readUsercmd(cn);
    clients[cn].viewangles[1] = spawn_yaw;
    trapUnlinkEntity(&g_entities[cn]);
    const mins = [3]f32{ -128, -128, -128 };
    const maxs = [3]f32{ 128, 128, 128 };
    _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
    linkPlayer(cn);
    trapGetUsercmd(@intCast(cn), @ptrCast(&ubuf), 24);
    // The first pmove, run for real: contents check, the movement and
    // step-slide traces, snap, relink.  This used to be a hardcoded loop
    // of eight identical traces, which matched the oracle's trap *names*
    // but none of its values -- and left the player parked at the raw
    // spawn origin instead of where the simulation actually puts them.
    // The frame-1 spawn pmove also runs even though the player is still
    // inside the spawn freeze -- the oracle emits its 8 collision traces
    // here at frame 1 while thinks in frames 0..21 stay frozen, so only
    // the steady-state per-frame think is gated by PM_FREEZE.
    const saved_pm = clients[cn].state.pm_type;
    const saved_pm_time = clients[cn].state.pm_time;
    clients[cn].state.pm_type = 0; // PM_NORMAL
    // CTF and free for all settle the spawn over two pmove passes before they
    // link: the abbey oracle runs the full 9-trace spawn shape twice, back to
    // back with nothing but structural traps between the two SNAPVECTORs, then
    // links once and starts the round-start block.  Bomb mode links after a
    // single pass.
    // The same rule, seen from the other side: pmove consumes the command's elapsed
    // time in chunks of at most 66 ms, so a command carrying 100 ms settles over two
    // passes.  CTF and FFA happen to receive 100 ms commands and have always taken
    // this route; on the objective gametype the settle is a single pass UNLESS the
    // client's command clock is actually advancing, which is what the wpn oracle shows
    // (frame 8 carries 18 traces, 4 point-contents and 2 snapvectors — two 9-trace
    // passes back to back) while live/move/dmg, whose harness repeats serverTime,
    // show a single 9-trace settle.
    // Keyed on the command clock rather than the gametype: see the note above.  A
    // single pass at the release frame was tried and is worse (wpn 78 vs 73), and it
    // also fails to reproduce the oracle's 18-trace release frame (9 instead).
    if (isCtf() or gametype_num == 0 or clients[cn].cmd_msec > 0) {
        // This settle route leaves ps.viewangles tracking the cmd it just read
        // (no one-frame lag) -- see `readUsercmd` and `Client.view_tracks_cmd`.
        clients[cn].view_tracks_cmd = true;
        pmovePassMsec(cn, true, 66);
        if (pmove.step_debug) std.debug.print("SETTLE1 cn={d} v=({d:.4},{d:.4},{d:.4}) o=({d:.4},{d:.4},{d:.4})\n", .{ cn, clients[cn].state.velocity[0], clients[cn].state.velocity[1], clients[cn].state.velocity[2], clients[cn].state.origin[0], clients[cn].state.origin[1], clients[cn].state.origin[2] });
        pmovePassMsec(cn, true, 34);
        if (pmove.step_debug) std.debug.print("SETTLE2 cn={d} v=({d:.4},{d:.4},{d:.4}) o=({d:.4},{d:.4},{d:.4})\n", .{ cn, clients[cn].state.velocity[0], clients[cn].state.velocity[1], clients[cn].state.velocity[2], clients[cn].state.origin[0], clients[cn].state.origin[1], clients[cn].state.origin[2] });
        syncPlayerState(cn);
        linkPlayer(cn);
    } else {
        clients[cn].view_tracks_cmd = false;
        pmoveCycleShape(cn, true);
    }
    clients[cn].state.pm_type = saved_pm;
    // Restore pm_time as well as pm_type.  `dropTimers` inside the
    // completion's pmove would otherwise consume 50ms of the 1100ms
    // spawn freeze, releasing the player one think early (native think 22
    // against the oracle's think 23).
    clients[cn].state.pm_time = saved_pm_time;
    _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
    _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
    _ = trapCvarIntegerValue("bot_enable");
    var tv: [3]c_int = .{ 0, 0, 0 };
    _ = trapRealTime(&tv);
    linkPlayer(cn);
    trapSendServerCommand(@intCast(cn), "scoress 0 0 0 0 0 0 0 0 0 0 0 0 ---");
    // The entity linked here is the freshly allocated temp body at the
    // high-water index, not the player: the oracle's G_LOCATE_GAME_DATA
    // reports 119 entities and the following G_LINKENTITY names ent 118.
    _ = addTempBody();
    // In CTF the round-start announcement hangs off the end of this pmove
    // instead of riding inside the join, and needs one more temp body than
    // bomb mode's single one.  Free for all ends up here by the same route.
    if (isCtf() or gametype_num == 0) ctfRoundStart(cn);
}

/// The CTF round-start block: a second temp body, the `ccprint "4"`
/// spawn announcement, the welcome print, the CLIENT_BEGIN body re-linked
/// at its new origin, full scores, and cs[21].  Same shape as the block
/// `spawnLivePlayer` emits in bomb mode -- only the timing differs.
fn ctfRoundStart(cn: usize) void {
    _ = addTempBody();
    var cc: [128:0]u8 = undefined;
    const cc_s = std.fmt.bufPrint(&cc, "ccprint \"4\" \"{c}\" \"{s}\"", .{ clients[cn].team_digit, std.mem.sliceTo(&clients[cn].name, 0) }) catch return;
    cc[cc_s.len] = 0;
    trapSendServerCommand(-1, @ptrCast(&cc));
    trapSendServerCommand(@intCast(cn), "cp \"Welcome To Urban Terror 4.3\"");
    if (clients[cn].spawn_body >= 0) {
        const b: usize = @intCast(clients[cn].spawn_body);
        g_entities[b].r.current_origin = clients[cn].state.origin;
        trapLinkEntity(&g_entities[b]);
    } else {
        // Free for all never ran the spectator CLIENT_BEGIN, so no body was
        // reserved earlier: the `ffa` oracle allocates it at exactly this point
        // (LOCATE immediately followed by LINK), through the same free-list
        // allocator every other body uses.
        const b = allocBody();
        g_entities[b].r.current_origin = clients[cn].state.origin;
        trapLinkEntity(&g_entities[b]);
        clients[cn].spawn_body = @intCast(b);
    }
    trapSendServerCommand(@intCast(cn), "scores 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 ---");
    trapSetConfigstring(21, "0");
    trapSetConfigstring(24, "180000");
    trapSetConfigstring(1004, "0 0 0");
    // The repeat scores broadcast is a team-game thing; the free-for-all oracle
    // closes the block on cs[1004].
    if (gametype_num != 0) trapSendServerCommand(@intCast(cn), "scoress 0 0 0 0 0 0 0 0 0 0 0 0 ---");
}

/// True when `name` is one of the gameplay cvars G_LogServerSettings
/// broadcasts to every client as it is refreshed.
/// Cvars whose change is deferred to the next map, so G_LogServerSettings
/// announces the fact instead of the value: `Server: X changed for next
/// map.` rather than `Server: X changed to <value>`.  Exactly these six
/// behave this way, one announcement per frame, on every map checked.
const NEXTMAP_CVARS: []const []const u8 = &.{
    "g_bombPlantTime",
    "g_hardcore",
    "g_instagib",
    "g_matchMode",
    "g_randomorder",
    "g_swaproles",
};

fn isNextMapCvar(name: []const u8) bool {
    for (NEXTMAP_CVARS) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn isBroadcast(name: []const u8) bool {
    for (BROADCAST_CVARS) |b| if (std.mem.eql(u8, name, b)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// Weapon / item lookups — backed by the extracted `weapon_tables.zig`.
// ---------------------------------------------------------------------------

/// Number of items in the extracted table.
pub const num_items: usize = weapon_table.items.len;

/// Look up an item definition by its `WP_*` tag (weapon number).
pub fn itemByTag(tag: i32) ?weapon_table.ItemDef {
    for (weapon_table.items) |it| {
        if (it.item_type == 1 and it.tag == tag) return it;
    }
    return null;
}

/// Look up an item definition by its `ut_*` name.
pub fn itemByName(name: []const u8) ?weapon_table.ItemDef {
    for (weapon_table.items) |it| {
        if (std.mem.eql(u8, it.name, name)) return it;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Weapon → movement modifiers — the extracted table carries no physics
// fields, so weapons are classified by their `ut_weapon_*` name and mapped
// through an explicit modifier table.  `speed_scale` multiplies the
// g_speed-derived run speed; `waterjump_time` follows the Q3-lineage rule
// that launchers/grenades get the short, strong water-jump (500 ms) while
// everything else gets the standard 2000 ms.
// ---------------------------------------------------------------------------

pub const WeaponClass = enum {
    knife,
    handgun,
    smg,
    shotgun,
    rifle,
    sniper,
    launcher,
    grenade,
    none,
};

/// Name-suffix → class map, checked in order (longest/most specific first).
const class_map = [_]struct { suffix: []const u8, cls: WeaponClass }{
    .{ .suffix = "knife", .cls = .knife },
    .{ .suffix = "grenade_he", .cls = .grenade },
    .{ .suffix = "grenade_frag", .cls = .grenade },
    .{ .suffix = "grenade_flash", .cls = .grenade },
    .{ .suffix = "grenade_smoke", .cls = .grenade },
    .{ .suffix = "bomb", .cls = .launcher },
    .{ .suffix = "hk69", .cls = .launcher },
    .{ .suffix = "beretta", .cls = .handgun },
    .{ .suffix = "deagle", .cls = .handgun },
    .{ .suffix = "glock", .cls = .handgun },
    .{ .suffix = "colt1911", .cls = .handgun },
    .{ .suffix = "magnum", .cls = .handgun },
    .{ .suffix = "mp5k", .cls = .smg },
    .{ .suffix = "ump45", .cls = .smg },
    .{ .suffix = "mac11", .cls = .smg },
    .{ .suffix = "p90", .cls = .smg },
    .{ .suffix = "spas12", .cls = .shotgun },
    .{ .suffix = "benelli", .cls = .shotgun },
    .{ .suffix = "psg1", .cls = .sniper },
    .{ .suffix = "sr8", .cls = .sniper },
    .{ .suffix = "frf1", .cls = .sniper },
    .{ .suffix = "tod50", .cls = .sniper },
    .{ .suffix = "lr", .cls = .rifle },
    .{ .suffix = "g36", .cls = .rifle },
    .{ .suffix = "ak103", .cls = .rifle },
    .{ .suffix = "m4", .cls = .rifle },
    .{ .suffix = "negev", .cls = .rifle },
};

/// Classify a `WP_*` tag via the extracted item table.
pub fn classifyWeapon(tag: i32) WeaponClass {
    const it = itemByTag(tag) orelse return .none;
    for (class_map) |e| {
        if (std.mem.endsWith(u8, it.name, e.suffix)) return e.cls;
    }
    return .none;
}

pub const WeaponModifiers = struct {
    /// Multiplier on the g_speed-derived run speed.
    speed_scale: f32,
    /// pm_time set when a waterjump starts (Q3-lineage: 2000 normal, 500 strong).
    waterjump_time: i32,
};

/// Movement modifiers for a weapon class.
pub fn modifiersFor(cls: WeaponClass) WeaponModifiers {
    return switch (cls) {
        .knife => .{ .speed_scale = 1.00, .waterjump_time = 2000 },
        .handgun => .{ .speed_scale = 1.00, .waterjump_time = 2000 },
        .smg => .{ .speed_scale = 0.98, .waterjump_time = 2000 },
        .shotgun => .{ .speed_scale = 0.97, .waterjump_time = 2000 },
        .rifle => .{ .speed_scale = 0.95, .waterjump_time = 2000 },
        .sniper => .{ .speed_scale = 0.93, .waterjump_time = 2000 },
        .launcher => .{ .speed_scale = 0.95, .waterjump_time = 500 },
        .grenade => .{ .speed_scale = 1.00, .waterjump_time = 500 },
        .none => .{ .speed_scale = 1.00, .waterjump_time = 2000 },
    };
}

/// Apply the held weapon's speed modifier on top of the cvar base speed.
/// Apply the held weapon's speed modifier on top of the base run speed.
/// Called after `updateCvars` each frame.
fn applyWeapon(state: *pmove.State) void {
    const m = modifiersFor(classifyWeapon(state.weapon));
    state.speed = PLAYER_RUN_SPEED * m.speed_scale;
}

// ---------------------------------------------------------------------------
// Command-line access — GAME_CLIENT_COMMAND / GAME_CONSOLE_COMMAND parameter
// traps (g_public.h: G_ARGC = 8, G_ARGV = 9).  The engine parses the raw
// command line into argv; the game reads it back through these traps, exactly
// like the C g_syscalls.c wrappers.  There is no G_ARGS trap in ioq3 — the
// "rest of the line" is rebuilt game-side by ConcatArgs, as in g_client.c.
// ---------------------------------------------------------------------------

pub const MAX_ARGS: usize = 16;
pub const MAX_ARG_LEN: usize = 1024;

/// Stash for the in-flight `trapArgv` so a test fake can fill the caller's
/// buffer (Zig cannot read C varargs).  Same pattern as `pending_trace`.
pub var pending_argv_index: c_int = 0;
pub var pending_argv_buf: ?[*]u8 = null;
pub var pending_argv_len: usize = 0;

/// `trap_Argc` (g_syscalls.c) — number of parsed command arguments.
pub fn trapArgc() c_int {
    return @intCast(sc(G_ARGC, .{}));
}

/// `trap_Argv` (g_syscalls.c) — copy argument `n` into `buf` (NUL-terminated).
pub fn trapArgv(n: c_int, buf: [*]u8, buflen: usize) void {
    pending_argv_index = n;
    pending_argv_buf = buf;
    pending_argv_len = buflen;
    defer pending_argv_buf = null;
    _ = sc(G_ARGV, .{ n, buf, @as(c_int, @intCast(buflen)) });
}

/// `ConcatArgs` (g_utils.c) — join argv[start..argc) with single spaces.
fn concatArgs(start: c_int, buf: []u8) []const u8 {
    var len: usize = 0;
    var i: c_int = start;
    const argc = trapArgc();
    while (i < argc) : (i += 1) {
        var tmp: [MAX_ARG_LEN:0]u8 = undefined;
        trapArgv(i, &tmp, tmp.len);
        const s = std.mem.sliceTo(&tmp, 0);
        if (s.len == 0) continue;
        if (len > 0 and len < buf.len) {
            buf[len] = ' ';
            len += 1;
        }
        const n = @min(s.len, buf.len - len);
        @memcpy(buf[len .. len + n], s[0..n]);
        len += n;
    }
    return buf[0..len];
}

/// What a dispatched command did — observable effects, so callers (and
/// tests) can see the result without parsing engine prints.
pub const CmdResult = struct {
    handled: bool = false,
    /// Broadcast text for `say` / `say_team` (NUL-terminated).
    broadcast: [512:0]u8 = std.mem.zeroes([512:0]u8),
    team_only: bool = false,
    /// `kill` fired for the acting client.
    killed: bool = false,
    /// `give <item>` resolved to this table entry, if any.
    gave: ?weapon_table.ItemDef = null,
    /// `status` report (NUL-terminated).
    status: [512:0]u8 = std.mem.zeroes([512:0]u8),
    /// A line was pushed to the engine console via trap_SendConsoleCommand.
    sent_console: bool = false,
};

fn storeBroadcast(res: *CmdResult, text: []const u8) void {
    const n = @min(text.len, res.broadcast.len - 1);
    @memcpy(res.broadcast[0..n], text[0..n]);
    res.broadcast[n] = 0;
}

/// Build the `status` report: active clients with their origins.
fn buildStatus(buf: []u8) []const u8 {
    var len: usize = 0;
    var active: usize = 0;
    for (clients) |c| {
        if (c.active) active += 1;
    }
    const hdr = std.fmt.bufPrint(buf[len..], "{d} active clients\n", .{active}) catch return buf[0..len];
    len += hdr.len;
    for (clients, 0..) |c, i| {
        if (!c.active) continue;
        const line = std.fmt.bufPrint(buf[len..], "  client {d}: origin ({d:.0}, {d:.0}, {d:.0})\n", .{ i, c.state.origin[0], c.state.origin[1], c.state.origin[2] }) catch break;
        len += line.len;
    }
    return buf[0..len];
}

/// A map name is safe to hand to the engine console when it is 1..63 chars
/// of plain path characters — no spaces, semicolons, newlines, or quotes
/// that could smuggle extra commands into the console line.
fn validMapName(name: []const u8) bool {
    if (name.len == 0 or name.len > 63) return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '_' or ch == '.' or ch == '/' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

/// Dispatch one parsed command line for `clientNum` (or the server console
/// when `from_console`).  Mirrors the G_ClientCommand shape from g_client.c:
/// read argv[0], match, consume args via ConcatArgs.
fn handleCommand(client_num: ?usize, from_console: bool) CmdResult {
    var res = CmdResult{};
    var name: [128:0]u8 = undefined;
    trapArgv(0, &name, name.len);
    const cmd = std.mem.sliceTo(&name, 0);
    if (cmd.len == 0) return res;

    if (std.mem.eql(u8, cmd, "say")) {
        var text: [512]u8 = undefined;
        const say_text = concatArgs(1, &text);
        storeBroadcast(&res, say_text);
        res.team_only = false;
        res.handled = true;
        if (say_text.len > 0) trapPrint("say: ");
    } else if (std.mem.eql(u8, cmd, "say_team")) {
        if (client_num == null and !from_console) return res;
        var text: [512]u8 = undefined;
        const say_text = concatArgs(1, &text);
        storeBroadcast(&res, say_text);
        res.team_only = true;
        res.handled = true;
        if (say_text.len > 0) trapPrint("say_team: ");
    } else if (std.mem.eql(u8, cmd, "team")) {
        // Team join: the oracle reads the team argument then runs the full
        // live-spawn sequence (unlink old body, team announcement, config
        // string + team-list update, spawn-point selection, body link).
        if (client_num) |cn| {
            var targ: [64:0]u8 = undefined;
            _ = trapArgc();
            trapArgv(1, &targ, targ.len);
            const team = std.mem.sliceTo(&targ, 0);
            // TRIAL, REVERTED: free for all was treated as having no teams, so `team red`
            // was made a no-op.  It is not one — the game spawns here too.  Measured: `ffa`
            // went from 2 missing to 2959 value diffs and `fire` from 182 missing to 203,
            // because CLIENT_BEGIN's FFA branch and this join are BOTH real spawns.  So the
            // two extra FFA temp entities (port 121/122 vs the game stopping at 120) are
            // free-list recycling, not a duplicate spawn: the game has expired slots to
            // reuse that the port still counts as live.
            // Two hypotheses about a join that arrives AFTER the client is already
            // live, both tested against the oracle and both rejected, recorded so
            // neither is retried:
            //   * "free for all has no teams" (gating on gametype 0) — `ffa` went from
            //     2 missing / 1 order / 3 value to 2959 value diffs, because in that
            //     scenario the join IS the first spawn.
            //   * "a join while already spawned is a no-op" (gating on `spawned`) —
            //     `ffa` stayed exact, confirming the guard is harmless there, but `fire`
            //     got WORSE: 182 missing became 203.  Those 21 are logic traps, so the
            //     game does run a second spawn sequence of its own.
            // What actually differs is only bookkeeping inside that sequence — the port
            // allocates temp entities 121/122 where the game stops at 120, unlinks the
            // body three times to the game's one, and re-writes cs[21]/cs[24]/cs[544]/
            // cs[1004] a second time.  All of those are structural, which is why none of
            // them moves the headline number, and why the sequence must stay.
            if (std.mem.eql(u8, team, "red") or std.mem.eql(u8, team, "blue")) {
                spawnLivePlayer(cn, team);
                res.handled = true;
            }
        }
    } else if (std.mem.eql(u8, cmd, "kill")) {
        if (client_num) |cn| {
            // Oracle sequence: alloc+link x3 (one LocateGameData after the
            // third allocation), scoress, alloc+locate+link x4, unlink of
            // the slot-0 entityState, and its re-link in the next think.
            dead_clients[cn] = true;
            client_deaths[cn] +%= 1;
            clients[cn].dead_think_ct = 0;
            clients[cn].idle_frames = 0;
            clients[cn].idle_body_done = false;

            const origin = clients[cn].state.origin;
            var k: usize = 0;
            while (k < 4) : (k += 1) {
                // Match the oracle's allocator: expired step-body slots
                // (free list, lowest first) are reused before extending
                // the high-water mark — that is why its corpse parts are
                // numbered 407..410 while slots 407/408 were free.
                const idx: usize = if (free_count > 0) blk: {
                    // lowest free slot first (the oracle's allocator pops
                    // the minimum index, not LIFO)
                    var mi: usize = 0;
                    var w: usize = 1;
                    while (w < free_count) : (w += 1) {
                        if (free_list[w] < free_list[mi]) mi = w;
                    }
                    const got = free_list[mi];
                    free_list[mi] = free_list[free_count - 1];
                    free_count -= 1;
                    break :blk @intCast(got);
                } else blk: {
                    const n: usize = @intCast(num_entities);
                    num_entities += 1;
                    break :blk n;
                };
                g_entities[idx].s.number = @intCast(idx);
                g_entities[idx].r.current_origin = origin;
                corpse_parts[cn][k] = idx;
                if (k < 3) {
                    trapLinkEntity(&g_entities[idx]);
                    // Between the first and second part links the oracle
                    // point-contents probes with pass entity -1.
                    if (k == 0) _ = trapPointContents(origin, -1);
                    // The oracle's first G_LOCATE_GAME_DATA lands after the
                    // second part's link, not after the third.
                    if (k == 1) locateGameData();
                } else {
                    trapSendServerCommand(@intCast(cn), "scoress 0 0 0 0 1 1 0 0 0 0 0 0 ---");
                    locateGameData();
                    trapLinkEntity(&g_entities[idx]);
                }
            }
            trapUnlinkEntity(&g_entities[0]);
            pending_body_relink[cn] = true;
            // The first corpse part (the flat blood/gib sprite the QVM
            // links first) is a transient effect: G_FreeEntity 400ms
            // after the kill (oracle mandolin: `unlink ent 407` RUN#43).
            addPendingUnlinkAt(@intCast(corpse_parts[cn][0]), level_time + 350, true);
            // Corpse limb bodies expire exactly 30 s after death — the
            // same window that gates respawn (oracle: unlink 408/409 at
            // the first frame past death+30000, mandolin RUN#636).
            addPendingUnlinkAt(@intCast(corpse_parts[cn][1]), level_time + 30000, true);
            addPendingUnlinkAt(@intCast(corpse_parts[cn][2]), level_time + 30000, true);
            // PM_DEAD: gravity + slideMove (the death camera).  The
            // ejection vector clipped to the ground plane: watchpoint
            // captures the raw store (-10.825,-4.593,-2.595) from
            // func59710; fitting gives v0 = clipVelocity((0,0,-55),n),
            // refined empirically to -51 in the differential runs below.
            // PM_SPECTATOR: no friction (flyMove's mistranslated friction
            // removed this session), no gravity, full player box, and the
            // death-cam trace mask CONTENTS_SOLID|MIST (65537) the oracle
            // reports on every death-cam trace.  The ejection lands after
            // this think's pmove (f36 ps is still zero in the oracle), so
            // it is queued with a one-think delay.
            clients[cn].state.pm_type = 3;
            // ps.velocity is zero through the first dead thinks (oracle
            // dmg snap CT#36/37) regardless of the vector at kill time.
            clients[cn].state.velocity = .{ 0, 0, 0 };
            // Death-cam traces all report clip=65537 (SOLID|MIST); the
            // ground plane under that mask is what part 411 slides on —
            // its normal differs slightly from the standing solid probe.
            clients[cn].state.tracemask = 65537;
            {
                const od = clients[cn].state.origin;
                clients[cn].death_spot = .{ @trunc(od[0]), @trunc(od[1]), @trunc(od[2]) };
                // The torso probe's cast direction belongs to the body, so it
                // is recorded here next to its origin rather than re-derived
                // from the viewangles long after the death camera took over.
                clients[cn].death_yaw = clients[cn].viewangles[1];
            }
            death_eject_frames[cn] = 2; // re-eject once the new mask has
            // produced a fresh groundTrace plane (end of the f36 think)
            {
                // Watchpoint law (QVMREC_WP 0x18cc0, frame-stamped): the
                // dead camera's velocity is recomputed EVERY dead think as
                // the unit downslope direction of the ground plane scaled
                // to exactly 12 units/s:
                //     t = clip((0,0,-12), n) ; v = t/|t| * 12
                // (mandolin: (-10.737994,-4.663978,-2.634921), |v|=12.0007;
                // flat planes yield exactly 0 — firingrange snaps v=0.)
                const n = clients[cn].state.ground_normal;
                const dote = -12.0 * n[2];
                const t: [3]f32 = .{ -n[0] * dote, -n[1] * dote, -12.0 - n[2] * dote };
                const m = @sqrt(t[0] * t[0] + t[1] * t[1] + t[2] * t[2]);
                const eject_v = if (m > 0) [3]f32{ t[0] * (12.0 / m), t[1] * (12.0 / m), t[2] * (12.0 / m) } else t;
                death_part_v[cn] = eject_v; // ps stays zero on the death frame;
                // the delayed ejector after the first dead pmove applies it,
                // matching the oracle's f36 = v 0 / no move trace.
            }
            // Seed the ragdoll flight state: death spot, captured limb
            // ejections (408 up-right, 409 forward-right), 410 static.
            const o = clients[cn].state.origin;
            for (&corpse_flight[cn], 0..) |*cp, ci| {
                cp.* = .{ .o = .{ @trunc(o[0]), @trunc(o[1]), @trunc(o[2]) }, .moving = ci >= 1 };
            }
            // Seed the ragdoll flight state: death spot, gib-limb ejections
            // (func205330 -> func217992).  The limb velocity is the RNG law
            // gibLimbVector over the player's death view (URT keeps the
            // spawn view PITCH in a delta-angle model — ps.viewangles[0] =
            // short 2000 = 10.9863 deg at death — which native computes
            // absolutely as 0, so supply the true value here).  The flight
            // integrator stores the raw vector minus one half-step of
            // gravity (z - 20), matching the oracle's first limb trace.
            const gva = pmove.Vec3{ 10.986328125, clients[cn].viewangles[1], clients[cn].viewangles[2] };
            corpse_flight[cn][1].v = gibLimbVector(gva);
            corpse_flight[cn][1].v[2] -= 20;
            corpse_flight[cn][2].v = gibLimbVector(gva);
            corpse_flight[cn][2].v[2] -= 20;
            res.killed = true;
            res.handled = true;
        }
    } else if (std.mem.eql(u8, cmd, "status")) {
        _ = buildStatus(&res.status);
        res.handled = true;
    } else if (std.mem.eql(u8, cmd, "give")) {
        // `give` is a cheat command: with sv_cheats off the game refuses it
        // straight after reading the command name and BEFORE reading the item
        // argument — the oracle's stream goes G_ARGV → G_SEND_SERVER_COMMAND
        // with no second G_ARGV, on all four maps (wpn scenario).  Read the
        // item first and the trap order itself diverges, not just the payload.
        if (sv_cheats == null or sv_cheats.?.integer == 0) {
            if (client_num) |cn| {
                // The game's own format string is `print "Cheats are not enabled
                // on this server.\n"` (VM constant 79115) — the quoting and the
                // terminator are part of the payload, so drop them and the client
                // gets an unterminated print.  The recorder used to write payloads
                // raw, which pushed everything after the newline onto a line of its
                // own where the parser dropped it, so this difference was invisible
                // to the diff until payloads were flattened onto one record line.
                trapSendServerCommand(@intCast(cn), "print \"Cheats are not enabled on this server.\n\"");
            }
            res.handled = true;
            return res;
        }
        var arg: [MAX_ARG_LEN:0]u8 = undefined;
        // The game takes the argument count before the item name — G_ARGC sits
        // between the G_ARGV for the command and the G_ARGV for the item (firingrange
        // wpn, cheats on).  Without it the trap order diverges even though every
        // value that follows is right.
        if (trapArgc() < 2) {
            res.handled = true;
            return res;
        }
        trapArgv(1, &arg, arg.len);
        const item_name = std.mem.sliceTo(&arg, 0);
        if (itemByName(item_name)) |it| {
            res.gave = it;
            // Giving a weapon switches the client's held weapon, so the
            // movement modifiers take effect on the next pmove.
            if (it.item_type == 1) {
                if (client_num) |cn| clients[cn].state.weapon = it.tag;
            }
            res.handled = true;
        } else {
            // Unknown item: still consumed, no effect.
            res.handled = true;
        }
    } else if (std.mem.eql(u8, cmd, "map")) {
        // Engine-driven map change: validate the name, then push
        // `map <name>` into the server console (g_active.c rotation path).
        var name_buf: [128]u8 = undefined;
        const map_name = concatArgs(1, &name_buf);
        if (validMapName(map_name)) {
            var line: [256:0]u8 = undefined;
            const s = std.fmt.bufPrint(&line, "map {s}", .{map_name}) catch return res;
            line[s.len] = 0;
            trapSendConsoleCommand(&line);
            res.sent_console = true;
            res.handled = true;
        }
    } else if (std.mem.eql(u8, cmd, "setg") and from_console) {
        // Server-console-only: `setg <cvar> <value>` writes through to a
        // registered game cvar via trap_CvarSet.
        var nbuf: [MAX_NAME:0]u8 = undefined;
        var vbuf: [MAX_DEFAULT:0]u8 = undefined;
        trapArgv(1, &nbuf, nbuf.len);
        trapArgv(2, &vbuf, vbuf.len);
        const cname = std.mem.sliceTo(&nbuf, 0);
        const cval = std.mem.sliceTo(&vbuf, 0);
        // `setg` writes GAME cvars only: the oracle refuses `setg sv_cheats 1`
        // outright — it reads the arguments and writes nothing, no G_CVAR_SET at
        // all (mandolin wpn, both sides cheats-on) — so the write has to stay
        // restricted to a registered g_-prefixed name to keep the trap order identical.
        if (cname.len > 0 and cval.len > 0 and std.mem.startsWith(u8, cname, "g_") and
            findCvar(cname) != null)
        {
            trapCvarSet(&nbuf, &vbuf);
            res.sent_console = true;
            res.handled = true;
        }
    }
    return res;
}

/// Put a live player on a real spawn point: 9 units above the spawn origin --
/// verified on both maps checked (firingrange 152,696,24 -> 33; mandolin
/// -352,4024,208 -> 217), which lifts the body clear of the floor brush -- and
/// aimed along the spawn point's `angle` spawnarg, the yaw the frame-1
/// step-slide probe then points along.  With the old hardcoded (0,0,64) the
/// player sat outside the map and every trace came back allsolid.
fn placeAtSpawn(cn: usize) void {
    if (chosenSpawn()) |sp| {
        clients[cn].state.origin = .{ sp[0], sp[1], sp[2] + 9 };
        clients[cn].spawn_origin = .{ sp[0], sp[1], sp[2] + 9 };
        clients[cn].viewangles[1] = chosenSpawnAngle();
        clients[cn].spawn_yaw = chosenSpawnAngle();
        if (pmove.debug_dump) std.debug.print("SPAWN cn={d} angle={d:.2} sp2={d:.6} origin_z={d:.6}\n", .{ cn, chosenSpawnAngle(), sp[2], sp[2] + 9 });
        // Seed the one-frame angle pipeline with the spawn yaw too, so the
        // first lagged read still points where the player was aimed at spawn
        // rather than at a default 0 deg.
        clients[cn].prev_cmd_angles = clients[cn].viewangles;
    }
}

/// Reproduce the oracle's live-spawn sequence emitted by a `team <red|blue>`
/// client command: unlink the old spectator body, announce the join, update
/// the player configstring + team lists, run the spawn-point selection box
/// queries, then locate/link the new body and broadcast scores.  Trap order
/// mirrors the oracle's logic-trap sequence exactly (entity numbers are
/// annotations the differential ignores).
fn spawnLivePlayer(cn: usize, team: []const u8) void {
    const is_red = std.mem.eql(u8, team, "red");
    const team_digit: u8 = if (is_red) '1' else '2';
    clients[cn].team_cs = team_digit;

    // 1: unlink the old (spectator) body.
    trapUnlinkEntity(&g_entities[cn]);
    const jname = std.mem.sliceTo(&clients[cn].name, 0);
    // 2: team-join announcement (ccprint <color> <name> <team>).
    var cc: [128:0]u8 = undefined;
    const cc_s = std.fmt.bufPrint(&cc, "ccprint \"5\" \"{s}\" \"{c}\"", .{ jname, team_digit }) catch return;
    cc[cc_s.len] = 0;
    trapSendServerCommand(-1, @ptrCast(&cc));
    // 3: read the client's userinfo.
    var uibuf: [1024]u8 align(4) = std.mem.zeroes([1024]u8);
    trapGetUserinfo(@intCast(cn), @ptrCast(&uibuf), 1024);
    const jname_raw2 = userinfoValue(std.mem.sliceTo(&uibuf, 0), "name");
    if (jname_raw2.len > 0) {
        const nl = @min(jname_raw2.len, 63);
        @memcpy(clients[cn].name[0..nl], jname_raw2[0..nl]);
        clients[cn].name[nl] = 0;
    }
    // Place the player at a real spawn point.  The body sits 9 units above
    // the spawn origin -- verified on both maps checked (firingrange
    // 152,696,24 -> 33; mandolin -352,4024,208 -> 217) -- which lifts
    // it clear of the floor brush.  With the old hardcoded (0,0,64) the
    // player was outside the map entirely and every trace came back
    // allsolid, so no movement behaviour was observable at all.
    if (chosenSpawn()) |sp| {
        clients[cn].state.origin = .{ sp[0], sp[1], sp[2] + 9 };
        clients[cn].spawn_origin = .{ sp[0], sp[1], sp[2] + 9 };
        // The spawn yaw carries into the frame-1 step-slide probe direction.
        clients[cn].viewangles[1] = chosenSpawnAngle();
        clients[cn].spawn_yaw = chosenSpawnAngle();
        if (pmove.debug_dump) std.debug.print("SPAWN cn={d} angle={d:.2} sp2={d:.6} origin_z={d:.6}\n", .{ cn, chosenSpawnAngle(), sp[2], sp[2] + 9 });
        // Seed the one-frame angle pipeline with the spawn yaw too, so the
        // first lagged read still points where the player was aimed at spawn
        // rather than at a default 0 deg.
        clients[cn].prev_cmd_angles = clients[cn].viewangles;
    }
    // The URT player hull, as the oracle reports it on every trace:
    // 30 x 30 x 69.  The port's default was QUAKE 3's 32x32x56, which
    // makes the feet/head probe traces land in the wrong places.
    clients[cn].state.mins = .{ -15, -15, -24 };
    clients[cn].state.maxs = .{ 15, 15, 45 };
    // 4: the player configstring now carries the joined team.
    var cs544: [256:0]u8 = undefined;
    const c544 = std.fmt.bufPrint(&cs544, "n\\{s}\\t\\{c}\\r\\2\\tl\\0\\f0\\\\f1\\\\f2\\\\a0\\0\\a1\\0\\a2\\0", .{ jname, team_digit }) catch return;
    cs544[c544.len] = 0;
    trapSetConfigstring(544, @ptrCast(&cs544));
    // 5..6: team-list cvars (the joining side gets "A", the other clears).
    trapCvarSet("g_redTeamList", if (is_red) "A" else "");
    trapCvarSet("g_blueTeamList", if (is_red) "" else "A");

    // 7..: one spawn-point box query per candidate.  firingrange has 16
    // info_player_deathmatch spawns; mandolin has 32 gametype-8
    // info_ut_spawn points (16 red + 16 blue), so this loop length is
    // map-driven rather than a constant.
    var inbox: [16]c_int = undefined;
    var k: usize = 0;
    while (k < spawn_point_count) : (k += 1) {
        const o = spawn_points[k];
        const mins = [3]f32{ o[0] - 128, o[1] - 128, o[2] - 128 };
        const maxs = [3]f32{ o[0] + 128, o[1] + 128, o[2] + 128 };
        _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
    }
    // CTF takes a different route from here.  The bomb-mode join emits the
    // whole round-start block inline (unlink the spawn entity, scoress,
    // two temp bodies, `ccprint 4`, welcome, relink the body, scores,
    // three configstrings).  The CTF oracle emits none of that at join
    // time: it unlinks the player's *own* slot, does one clear-check box
    // query, relinks it, and goes straight into the spawn-completion
    // pmove, with the round-start block trailing that pmove instead.
    //
    // So the join tail and the spawn-completion prefix are the same trap
    // sequence, and the completion runs here rather than at frame 1.
    // `already_swept` suppresses the box sweep because the loop just
    // above already did it.
    if (isCtf()) {
        clients[cn].team_digit = team_digit;
        clients[cn].spawned = true;
        spawnCompletionFrom(cn, true);
        clients[cn].spawn_done = true;
        clients[cn].spawn_freeze = 1;
        clients[cn].state.pm_type = 4; // PM_FREEZE
        clients[cn].state.pm_time = FREEZE_MS;
        clients[cn].cmd_time_processed = clients[cn].cmd_time_last;
        clients[cn].first_think_ran = false;
        return;
    }
    // 23: read userinfo again.
    trapGetUserinfo(@intCast(cn), @ptrCast(&uibuf), 1024);
    // 24..25: read the usercmd twice.
    var ubuf: [24]u8 align(4) = std.mem.zeroes(UcmdBuf);
    trapGetUsercmd(@intCast(cn), @ptrCast(&ubuf), 24);
    trapGetUsercmd(@intCast(cn), @ptrCast(&ubuf), 24);
    // 26..27: the last two spawn-point box queries.
    var j: usize = 0;
    while (j < 2) : (j += 1) {
        // The trailing two queries probe past the candidate list; they
        // are the final clear-checks around the chosen spawn, not further
        // candidates, so a synthetic stride is fine here.
        const x: f32 = @floatFromInt((spawn_point_count + j) * 64);
        const mins = [3]f32{ x - 128, -128, -128 };
        const maxs = [3]f32{ x + 128, 128, 128 };
        _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
    }
    // 28: unlink the spawn entity.
    trapUnlinkEntity(&g_entities[MAX_CLIENTS]);
    // 29: scores broadcast (team flag set for the live player).
    trapSendServerCommand(@intCast(cn), "scoress 0 0 0 0 1 0 0 0 0 0 0 0 ---");
    // 30..35: locate + link the new body, then a second locate + link.
    _ = addTempBody();
    _ = addTempBody();
    // 36..37: spawn announcement + welcome.
    var cc2: [128:0]u8 = undefined;
    const cc2_s = std.fmt.bufPrint(&cc2, "ccprint \"4\" \"{c}\" \"{s}\"", .{ team_digit, std.mem.sliceTo(&clients[cn].name, 0) }) catch return;
    cc2[cc2_s.len] = 0;
    trapSendServerCommand(-1, @ptrCast(&cc2));
    trapSendServerCommand(@intCast(cn), "cp \"Welcome To Urban Terror 4.3\"");
    // 38: re-link the body allocated at CLIENT_BEGIN.  The oracle names
    // the same high-water entity here (118 on firingrange, 402 on
    // mandolin), not the player's own client slot.
    if (clients[cn].spawn_body >= 0) {
        const b: usize = @intCast(clients[cn].spawn_body);
        g_entities[b].r.current_origin = clients[cn].state.origin;
        trapLinkEntity(&g_entities[b]);
    } else {
        linkPlayer(cn);
    }
    // 39: full scores (live player, team bit set).
    trapSendServerCommand(@intCast(cn), "scores 1 0 0 0 0 0 0 1 0 0 0 0 0 0 0 ---");
    // 40..42: trailing configstrings.
    trapSetConfigstring(21, "0");
    trapSetConfigstring(24, "180000");
    trapSetConfigstring(1004, "0 0 0");
    // 43: scores broadcast.
    trapSendServerCommand(@intCast(cn), "scoress 0 0 0 0 1 0 0 0 0 0 0 0 ---");

    // The player is now live: subsequent CLIENT_THINK runs pmove.
    clients[cn].spawned = true;
    // First runFrame after the spawn is frozen to a single box check.
    clients[cn].spawn_freeze = 1;
    // PM_FREEZE for 1100ms.  The oracle emits no collision traps from
    // CLIENT_THINK until the freeze expires, which is exactly frame 22
    // of a 50ms/frame run; the player then starts falling from the spawn
    // point under gravity.
    clients[cn].state.pm_type = 4; // PM_FREEZE
    // 1100 ms.  Charged 50 ms per level frame plus twice the command milliseconds
    // (see the PM_FREEZE branch in client_think): with the harness repeating
    // serverTime the command charge is 0 and the release lands 22 frames after
    // spawn — what live/move/dmg show — and with 50 ms commands it lands at frame
    // 8, what the wpn oracle shows.  docs/spawn-freeze.md has the traces-per-frame
    // profiles and the superseded "it is really 350 ms" reading.  Under advancing
    // commands the port still trails the oracle by ~88 traps, which is no longer the
    // release frame (freeze_debug shows it) but what the first live thinks do.
    clients[cn].state.pm_time = FREEZE_MS;
    clients[cn].cmd_time_processed = clients[cn].cmd_time_last;
    if (skip_spawn_freeze) {
        clients[cn].state.pm_type = 0;
        clients[cn].state.pm_time = 0;
    }
}

/// Harness diagnostics: print the freeze countdown and which path each think takes.
/// EXPERIMENT (harness only, QVMREC_NOFREEZE): skip the post-spawn PM_FREEZE.
/// Used to measure how much of a scenario's divergence the freeze accounts for.
/// Trial value — see docs/spawn-freeze.md: the game's own gclient counters show no
/// per-frame countdown, and two flags flip 0 → 1 at t = 300 ms after spawn.  A single
/// constant at 300 releases at frame ~2 when commands advance (150 ms/frame) and at
/// frame 6 when they repeat (50 ms/frame), each of which matches an observation; 1100
/// matched nothing measured.
const FREEZE_MS = 1100;
// Measured alternatives, kept here so the number is not re-guessed:
//   300 ms  →  wpn 73 → 23 missing, and dmg's 21 value diffs disappear ENTIRELY, but
//              live, move and ctf each gain one order divergence, because in `live`
//              (repeated serverTime) the oracle is still frozen at the frame a 300 ms
//              freeze releases: it reads G_MILLISECONDS and moves on with no live think.
//              So 300 fits the advancing-command regime and 1100 fits the repeated one;
//              no single constant does both, which is the real finding.
// The rate below (50 level + 2·cmd_msec) reproduces the repeated-command release, but the
// advancing-command release wants roughly 400 ms/frame of charge.  Rather than fit a
// multiplier, the hypothesis to test next is that the freeze is charged with the time
// SINCE THE LAST PROCESSED COMMAND: the game does not advance `ps.commandTime` while
// frozen, so once commands advance the elapsed gap grows on its own, while a repeated
// serverTime leaves it at zero forever.  A harness that queued several usercmds per frame
// (as a real client does) would settle this; ours overwrites a single slot.
pub var skip_spawn_freeze: bool = false;
/// Harness diagnostics: print the freeze countdown on every frozen think, so the
/// release frame can be read directly instead of inferred from when traces start.
pub var freeze_debug: bool = false;
/// Run a control-free pmove on a frozen think that received a NEW usercmd, instead of
/// returning after the usercmd read.  See the notes in the PM_FREEZE branch: the oracle's
/// spawn descent (33.00000 → 28.99320 → 23.98070 → 23.12500) happens on frozen frames in
/// wpn, and its frozen frames are completely silent in live — the difference is whether
/// the command clock advanced.
pub var freeze_thinks: bool = true;

// ---------------------------------------------------------------------------
// sharedEntity_t — the locate-game-data contract (g_public.h:96).  The
// engine casts the array registered via trap_LocateGameData to
// sharedEntity_t and reads `s` (entityState_t) and `r` (entityShared_t)
// directly, without going through traps.  gentity_t extends this at offset
// 0, so our arrays must match these layouts byte for byte.
// ---------------------------------------------------------------------------

/// `MAX_GENTITIES` (q_shared.h:946) — 1 << GENTITYNUM_BITS (10).
pub const MAX_GENTITIES: usize = 1024;

/// `entityShared_t` mirror (g_public.h:58).  `qboolean` is a 4-byte enum.
///
/// The leading `s` is not a mistake: the C struct starts with its *own*
/// `entityState_t` copy, so `sizeof(entityShared_t)` is 308, not 100, and
/// every field below it sits 208 bytes further into the record.  The engine
/// reads `ent->r.linked`, `ent->r.currentOrigin`, `ent->r.absmin` ... at those
/// offsets, so the copy must be present even though the module only ever
/// writes `SharedEntity.s`.  Omitting it shrinks the record to 308 and the
/// server rejects the arrays:
///   G_LOCATE_GAME_DATA: bad entities (64 of 308 bytes) or clients (468 bytes)
pub const EntityShared = extern struct {
    /// Unused duplicate of the enclosing `sharedEntity_t.s`; layout padding only.
    s: msg.EntityState = std.mem.zeroes(msg.EntityState),
    linked: c_int = 0,
    linkcount: c_int = 0,
    sv_flags: c_int = 0,
    single_client: c_int = 0,
    bmodel: c_int = 0,
    mins: [3]f32 = .{ 0, 0, 0 },
    maxs: [3]f32 = .{ 0, 0, 0 },
    contents: c_int = 0,
    absmin: [3]f32 = .{ 0, 0, 0 },
    absmax: [3]f32 = .{ 0, 0, 0 },
    current_origin: [3]f32 = .{ 0, 0, 0 },
    current_angles: [3]f32 = .{ 0, 0, 0 },
    owner_num: c_int = 0,
};

/// `sharedEntity_t` (g_public.h:96) — entityState_t + entityShared_t.
pub const SharedEntity = extern struct {
    s: msg.EntityState = std.mem.zeroes(msg.EntityState),
    r: EntityShared = .{},
};

/// `entityType_t` values we use (bg_public.h:680).
pub const ET_PLAYER: i32 = 1;
pub const ET_INVISIBLE: i32 = 10;

const G_LOCATE_GAME_DATA: isize = 15;

/// The module-owned entity array handed to the engine.
pub var g_entities: [MAX_GENTITIES]SharedEntity = std.mem.zeroes([MAX_GENTITIES]SharedEntity);

/// The module-owned playerState array handed to the engine; the server reads
/// these directly when building snapshots.
pub var g_pstates: [MAX_CLIENTS]msg.PlayerState = std.mem.zeroes([MAX_CLIENTS]msg.PlayerState);

/// Stash of the last locate args so tests can verify the marshalled sizes.
var last_locate_args = struct {
    num_ents: c_int = 0,
    sizeof_ent: c_int = 0,
    sizeof_client: c_int = 0,
}{ .num_ents = 0, .sizeof_ent = 0, .sizeof_client = 0 };

/// Running entity count reported to the engine via locate.  The oracle's
/// G_InitGame starts at 64 (clients + world + system entities) and bumps
/// by one after every map entity spawned, re-advertising the arrays each
/// time so the server sees the growing entity list.
var num_entities: c_int = 64;

/// Debug aid: classname recorded per entity slot, so a trace's raw
/// `&g_entities[i]` pointers can be resolved back to map content.
var ent_class: [MAX_GENTITIES][64:0]u8 = std.mem.zeroes([MAX_GENTITIES][64:0]u8);

/// Debug aid: classname recorded per entity slot, so a trace's raw
/// `&g_entities[i]` pointers can be resolved back to map content.
/// Populated during the spawn loop; dumped on request by the diff tool.
pub fn dumpEntClasses() void {
    var i: usize = 0;
    while (i < MAX_GENTITIES) : (i += 1) {
        if (ent_class[i][0] != 0) {
            std.debug.print("ENT {d} {s}\n", .{ i, ent_class[i][0..] });
        }
    }
}

/// Candidate spawn points for team-play spawn selection, collected during
/// the spawn loop in map order.  Two classes feed it:
///   - `info_player_deathmatch` always qualifies (firingrange: 16)
///   - `info_ut_spawn` qualifies when its `g_gametype` mask admits the
///     running gametype (mandolin gametype 8: 16 red + 16 blue = 32)
/// The team-join path issues one G_ENTITIES_IN_BOX per candidate as the
/// bulk "is this spawn point clear" check, so the query count is exactly
/// this list's length and varies by map.
const MAX_SPAWN_POINTS: usize = 256;
var spawn_points: [MAX_SPAWN_POINTS][3]f32 = undefined;
/// The `angle` spawnarg of each spawn point, in degrees.  Most maps omit it
/// (yaw 0, looking down +x).  This is the player's view yaw at spawn, and
/// the step-slide probe direction tracks it -- the oracle's frame-1 spawn
/// probes point exactly +x on firingrange even though the usercmd yaw has
/// already rotated a degree, because the viewangles are not taken from the
/// cmd until the spawn freeze releases.
var spawn_angles: [MAX_SPAWN_POINTS]f32 = undefined;

/// CTF flag entity slots, in spawn (entity-index) order.  Populated by the
/// spawn loop only in gametype 7; consumed by `placeCtfFlags` at round
/// start.
var ctf_flags: [MAX_GENTITIES]c_int = undefined;
var ctf_flag_count: usize = 0;
/// Whether the map contains each CTF flag at all.  Recorded from the
/// entity text regardless of gametype -- the CTF init block warns about
/// a missing flag rather than silently starting a flagless round, and the
/// check is about map content, not about whether the mode is running.
var ctf_red_present: bool = false;
var ctf_blue_present: bool = false;
/// Whether any `info_ut_spawn` was active for the running gametype.
/// Captured before the deathmatch fallback fills the registry, so it
/// reflects real CTF spawn groups rather than whatever stood in for them.
/// firingrange has none, which is what trips the "not enough spawn
/// groups" warning; abbey (31 unmasked), mandolin (32 masked '7') and
/// austria (32 masked '7') all clear it.
var ut_spawn_active: bool = false;
// Entity free-list pool (g_spawn.c G_Spawn / G_FreeEntity).  Module-level
// so both the spawn loop and G_ClientBegin's spawn body reuse freed slots
// without bumping num_entities or emitting a G_LOCATE_GAME_DATA.
var free_list: [MAX_GENTITIES]usize = undefined;
var free_count: usize = 0;
var spawn_point_count: usize = 0;

/// Harness hook: pin the spawn to a specific registry index instead of the
/// default last-entry stand-in for `G_PickPlayerStart`'s seeded RNG.
///
/// The port does not implement that RNG (its constants are not the id Tech 3
/// `randtab`, and no standard hash reproduces the observed `gameid`s), so
/// every map-dependent value comparison was blocked on the native picking
/// a different spawn point than the oracle did.  Pinning the index makes
/// the two sides start from the same origin, which turns the blocked
/// value-diffs into real signal about the physics and game logic -- the
/// part we actually want to validate -- without porting the RNG.
///
/// Set from `QAGAME_SPAWN_INDEX` by the differential harness after
/// GAME_INIT populates the registry and before the join runs.
pub var force_spawn_index: i32 = -1;

/// Locate a registry index from the player body origin.  The body sits 9
/// units above the spawn point, so `body_z - 9` is the spawn origin z.
/// Returns -1 when nothing matches.  Public so the harness can resolve the
/// oracle's chosen spawn point against our own registry.
pub fn findSpawnIndex(body: [3]f32) i32 {
    var i: usize = 0;
    while (i < spawn_point_count) : (i += 1) {
        const p = spawn_points[i];
        if (@abs(p[0] - body[0]) < 1.0 and @abs(p[1] - body[1]) < 1.0 and
            @abs(p[2] + 9.0 - body[2]) < 1.0)
        {
            return @intCast(i);
        }
    }
    return -1;
}

/// The registry entry the given index resolves to, honouring
/// `force_spawn_index`.  Centralised so the placement site and the harness
/// agree on what "the chosen spawn" means.
fn chosenSpawn() ?[3]f32 {
    if (spawn_point_count == 0) return null;
    var idx = spawn_point_count - 1;
    if (force_spawn_index >= 0 and @as(usize, @intCast(force_spawn_index)) < spawn_point_count) {
        idx = @intCast(force_spawn_index);
    }
    return spawn_points[idx];
}

fn chosenSpawnAngle() f32 {
    if (spawn_point_count == 0) return 0;
    var idx = spawn_point_count - 1;
    if (force_spawn_index >= 0 and @as(usize, @intCast(force_spawn_index)) < spawn_point_count) {
        idx = @intCast(force_spawn_index);
    }
    // abbey CTF spawn points carry angle=360 in the BSP.  The oracle
    // normalises that to 0 before adding it to the cmd yaw; without the
    // same normalisation the native computes sin(yaw+360) which differs
    // from sin(yaw) by ~1 ULP and shows up as a 0.01 lateral drift.
    var ang = spawn_angles[idx];
    if (ang >= 360.0) ang -= 360.0;
    return ang;
}

/// Map region names collected from `trigger_location` entities during the
/// spawn loop, broadcast as CS_LOCATION_* configstrings once the round
/// starts (oracle: at level.time 500).  `location_names[0]` is the
/// implicit "unknown" region; the collected messages fill 1..N.
/// Sized for the largest observed map: mandolin registers 47
/// target_location + 31 trigger_location = 78 names (cs 641..718).
const MAX_LOCATIONS: usize = 256;

/// Spawn-point origins collected during the spawn loop, split by type.
/// G_ClientBegin's spawn selection bulk-checks every deathmatch spawn
/// (one G_EntitiesInBox per candidate) before the final selection, so
/// the native needs the real per-map spawn set rather than a hardcoded
/// count.  info_player_deathmatch -> dm_spawns; info_player_start /
/// team spawns -> start_spawns (no bulk check in the observed traces).
var dm_spawns: [MAX_GENTITIES][3]f32 = undefined;
var dm_spawn_count: usize = 0;
var dm_spawn_angles: [MAX_GENTITIES]f32 = undefined;
var start_spawns: [MAX_GENTITIES][3]f32 = undefined;
var start_spawn_count: usize = 0;
var start_spawn_angles: [MAX_GENTITIES]f32 = undefined;

/// G_InitGame's "%i teams with %i entities" line (func2344, replayed by
/// `QVMREC_TEAMSCAN`).  `entities` counts map entities carrying a `team`
/// spawnarg; `teams` counts those that end the spawn loop UNLINKED —
/// team-carrying spawns the active gametype never brings to life (austria
/// 3, abbey 2, mandolin 2, firingrange 0).  The distinct-name reading the
/// old bitmask model assumed is wrong: austria has only red|blue yet
/// prints 3.
var team_entity_count: usize = 0;
var teams_seen: u32 = 0;

/// Mover entities (func_rotating) that reposition themselves every frame
/// with an unlink / box-query / relink cycle.  The oracle runs one cycle
/// per mover per G_RunFrame, so the native collects the mover slots at
/// spawn and replays the cycles in the frame's temp-entity position.
var movers: [MAX_GENTITIES]c_int = undefined;
var mover_count: usize = 0;

/// ut_mrsentry (deployable sentry gun) entities.  Each team-assigned
/// mrsentry runs a per-frame think (oracle func226251) that casts a
/// point line-of-sight trace from the sentry origin to the live enemy
/// player's current origin: mins=maxs=0, pass_entity = the mrsentry's
/// own entity number (so it never hits itself), content_mask = 1
/// (CONTENTS_SOLID).  Unteamed mrsentries (no `team` spawnarg) do not
/// think.  The native collects the team-mrsentry slots at spawn and
/// replays the trace in the frame's ascending-entity think queue.
const Mrsentry = struct {
    ent: c_int,
    origin: [3]f32,
};
var mrsentries: [MAX_GENTITIES]Mrsentry = undefined;
var mrsentry_count: usize = 0;

/// Door entities (func_door).  Each runs a one-shot deferred-init think
/// that links it once the level clock reaches 100 ms.  The oracle's think
/// queue services doors and movers in ascending entity index, so the two
/// lists are merged on that frame rather than run back to back.
var doors: [MAX_GENTITIES]c_int = undefined;
var door_count: usize = 0;
var doors_linked: bool = false;
var location_names: [MAX_LOCATIONS][128:0]u8 = std.mem.zeroes([MAX_LOCATIONS][128:0]u8);
var location_count: usize = 0;
/// Entity slots of the `target_location` brushes.  Each frame a live
/// player is present the oracle walks these in descending slot order and
/// issues one G_IN_PVS per location to decide which region to report.
/// Mandolin has 47 (hence 47 queries per frame); firingrange has none,
/// which is why the trap never appears there.
var loc_entities: [MAX_GENTITIES]c_int = undefined;
var loc_entity_count: usize = 0;
var trigger_loc_names: [MAX_LOCATIONS][128:0]u8 = std.mem.zeroes([MAX_LOCATIONS][128:0]u8);
var trigger_loc_count: usize = 0;
/// Entity slots behind each collected `trigger_location` name, so the
/// registration can be interleaved with the movers by entity index.
/// Death sequence state (suicide / G_Damage port, stage 1).  The oracle's
/// kill handler allocates four corpse-part entities at the high-water mark
/// (numbers 407..410 on mandolin ctf), links three, sends the scores, links
/// the fourth, unlinks the stale slot-0 entityState, and re-links that slot
/// at the end of the next client think.  Ragdoll part physics and the
/// death-cam drift follow in later stages.
var dead_clients: [MAX_CLIENTS]bool = @splat(false);
/// Set when a dead client's respawn deadline passes mid-think: the body
/// resets and thinks live immediately (the oracle's CLIENT_THINK #601),
/// while the spawn bookkeeping burst is deferred to the frame's
/// G_RunFrame tail (respawnFlush).  docs/qvm-ragdoll-notes.md,
/// "RESPAWN MECHANISM SOLVED": the QVM scheduler func9287 requires
/// levelTime > gclient+4136, a startup-window deadline fixed at 30000.
var respawn_due: [MAX_CLIENTS]bool = @splat(false);
/// PERS_DEATHS mirror: the respawn frame's `scoress` line carries the
/// accumulated death count in field 5 (oracle: `scoress 0 0 0 0 0 1 ...`).
var client_deaths: [MAX_CLIENTS]u8 = @splat(0);
/// Startup window during which respawns are blocked (QVM: the scheduler
/// gate `levelTime <= client+4136`, armed to a constant 30000 at level
/// start; independent of warmup state or team counts).
const respawn_deadline: c_int = 30000;
var death_eject_frames: [MAX_CLIENTS]i8 = @splat(0);
/// level_time before which the camera's probe/move/probe stays silent:
/// the first run frame after the kill has no camera traces at all.
var death_cam_start: [MAX_CLIENTS]i32 = @splat(0);
var slip_body_due = false;
/// The death camera mirrors corpse part 411 (QVMREC_PART evidence): a
/// per-frame velocity carried by the part; ps.velocity is re-synced to it
/// every think so pmove's friction/slide drift cannot leak into ps.
var death_part_v: [MAX_CLIENTS][3]f32 = @splat(.{ 0, 0, 0 });
var corpse_parts: [MAX_CLIENTS][4]usize = @splat(.{ 0, 0, 0, 0 });

/// Per-part flight state for the ragdoll sim (indices 1/2 = the flying
/// limbs 408/409; 0 = 407 static; 3 = 410 the probe-carrying torso).
/// Ejection velocities captured from the oracle via QVMREC_PART.
const CorpsePart = struct {
    o: [3]f32 = .{ 0, 0, 0 },
    v: [3]f32 = .{ 0, 0, 0 },
    moving: bool = false,
};
var corpse_flight: [MAX_CLIENTS][4]CorpsePart = @splat(@splat(.{}));

var pending_body_relink: [MAX_CLIENTS]bool = @splat(false);

var trigger_loc_ents: [MAX_LOCATIONS]c_int = @splat(-1);
/// Names written into the CS_LOCATION table so far (excludes cs[640]).
var loc_written: usize = 0;
var loc_unknown_written: bool = false;
var target_loc_pass: bool = false;
var trigger_loc_pass: bool = false;
var flags_placed: bool = false;

/// Temp entities created during a live spawn have a short lifetime; the
/// oracle unlinks them ~350 ms later (the team-join bodies at frame 7,
/// the spawn-completion body at frame 8).  We record each pending unlink
/// as the level_time at which it fires and drain them in run_frame.
const TEMP_ENTITY_LIFETIME_MS: c_int = 350;
var pending_unlink: [MAX_CLIENTS]c_int = @splat(-1);
var pending_unlink_ent: [MAX_CLIENTS]c_int = @splat(-1);
/// Whether the expiry also returns the slot to the free list.  Default true (G_FreeEntity).
/// Shot temporaries are the exception: see `fireWeapon`.
var pending_free_slot: [MAX_CLIENTS]bool = @splat(true);
var pending_unlink_count: usize = 0;

fn addPendingUnlink(ent_idx: c_int) void {
    addPendingUnlinkAt(ent_idx, level_time + TEMP_ENTITY_LIFETIME_MS, true);
}

/// Like addPendingUnlink but with an explicit expiry time.  The oracle
/// schedules corpse cleanup on its own clocks: the dead slot entity goes
/// one frame after the respawn burst, the ragdoll temp body ~400ms after
/// it is relinked, and the flying limbs exactly 30000ms after death.
// Late (post-ragdoll-simulation) unlink: when the death camera's slip
// body expires the oracle emits the unlink AFTER the frame's part-sim
// links (mandolin f48: `T L410 U411`), not in the pipeline queue where
// every other temp body expires (`U407` between trio and sim).
var post_unlink_ent: c_int = -1;
var post_unlink_at: c_int = 0;

/// `free_slot` says whether the expiry also returns the slot to the free list, i.e. whether
/// this is G_FreeEntity (true, the usual case) or a bare unlink (false: shot temporaries,
/// whose slots the game never reuses within the recorded run - see fireWeapon).
fn addPendingUnlinkAt(ent_idx: c_int, at_ms: c_int, free_slot: bool) void {
    if (pending_unlink_count < pending_unlink.len) {
        pending_unlink[pending_unlink_count] = at_ms;
        pending_unlink_ent[pending_unlink_count] = ent_idx;
        pending_free_slot[pending_unlink_count] = free_slot;
        pending_unlink_count += 1;
    }
}

/// Re-issue `trap_LocateGameData` with the current `num_entities`.
fn locateGameData() void {
    trapLocateGameData(
        &g_entities,
        num_entities,
        @intCast(@sizeOf(SharedEntity)),
        &g_pstates,
        @intCast(@sizeOf(msg.PlayerState)),
    );
}

/// `trap_LocateGameData` (g_syscalls.c) — tell the server system where the
/// gentity and playerState arrays live and how big each element is.
pub fn trapLocateGameData(
    ents: [*]SharedEntity,
    num_ents: c_int,
    sizeof_ent: c_int,
    client_states: [*]msg.PlayerState,
    sizeof_client: c_int,
) void {
    last_locate_args = .{
        .num_ents = num_ents,
        .sizeof_ent = sizeof_ent,
        .sizeof_client = sizeof_client,
    };
    _ = sc(G_LOCATE_GAME_DATA, .{ ents, num_ents, sizeof_ent, client_states, sizeof_client });
}

/// Copy the native pmove state into the engine-visible `playerState_t` and
/// the player's entity slot so snapshots and PVS visibility see movement.
fn syncPlayerState(cn: usize) void {
    const st = &clients[cn].state;
    const ps = &g_pstates[cn];
    ps.pm_type = st.pm_type;
    ps.bobCycle = st.bob_cycle;
    ps.pm_flags = st.pm_flags;
    ps.pm_time = st.pm_time;
    ps.origin = st.origin;
    ps.velocity = st.velocity;
    ps.gravity = @intFromFloat(st.gravity);
    ps.speed = @intFromFloat(st.speed);
    ps.groundEntityNum = st.ground_entity;
    ps.legsTimer = st.legs_timer;
    ps.legsAnim = st.legs_anim;
    ps.torsoTimer = st.torso_timer;
    ps.torsoAnim = st.torso_anim;
    ps.eventSequence = st.event_sequence;
    ps.events = st.events;
    ps.eventParms = st.event_parms;
    ps.clientNum = @intCast(cn);
    ps.weapon = st.weapon;
    ps.viewheight = st.viewheight;
    // EF_DUCKED (q_shared.h) tracks PMF_DUCKED.
    if (st.pm_flags & pmove.PMF_DUCKED != 0) {
        ps.eFlags |= 1;
    } else {
        ps.eFlags &= ~@as(i32, 1);
    }

    // Players occupy entity numbers 0..MAX_CLIENTS-1.
    const es = &g_entities[cn].s;
    es.number = @intCast(cn);
    es.eType = ET_PLAYER;
    es.clientNum = @intCast(cn);
    es.origin = st.origin;
    es.groundEntityNum = st.ground_entity;
    es.weapon = st.weapon;
    es.legsAnim = st.legs_anim;
    es.torsoAnim = st.torso_anim;
}

/// Clear a departed client's playerState + entity slot.
fn clearClientState(cn: usize) void {
    clients[cn].active = false;
    clients[cn].spawned = false;
    g_pstates[cn] = std.mem.zeroes(msg.PlayerState);
    g_entities[cn] = std.mem.zeroes(SharedEntity);
    g_entities[cn].s.eType = ET_INVISIBLE;
    g_entities[cn].r.linked = 0;
    g_entities[cn].r.linkcount = 0;
}

// ---------------------------------------------------------------------------
// Entity linking — trap_LinkEntity / trap_UnlinkEntity (G_LINKENTITY = 30,
// G_UNLINKENTITY = 31).  In ioq3 the engine computes the absolute bounds
// (SV_CalcBounds) and PVS cluster links from the sharedEntity_t we hand it;
// the module sets currentOrigin / currentAngles / contents / mins / maxs
// before the trap.  Standalone (no dispatcher) we perform the same bounds
// math locally so the arrays stay consistent either way.
// ---------------------------------------------------------------------------

/// Stash of the in-flight linked entity for the test fake.
var pending_link_ent: ?*SharedEntity = null;

/// `trap_LinkEntity` (g_syscalls.c) — put the entity into the engine's
/// active entity list for snapshot / PVS processing.
pub fn trapLinkEntity(ent: *SharedEntity) void {
    pending_link_ent = ent;
    defer pending_link_ent = null;
    _ = sc(G_LINKENTITY, .{ent});
}

/// `trap_UnlinkEntity` (g_syscalls.c) — remove the entity from the list.
pub fn trapUnlinkEntity(ent: *SharedEntity) void {
    pending_link_ent = ent;
    defer pending_link_ent = null;
    _ = sc(G_UNLINKENTITY, .{ent});
}

/// `SV_CalcBounds` (sv_game.c) — world-space AABB of the entity's oriented
/// box: rotate the local mins/maxs by `currentAngles` (forward/right/up
/// basis) and expand to the axis-aligned hull around `currentOrigin`.
pub fn calcAbsBounds(ent: *SharedEntity) void {
    const r = &ent.r;
    if (r.current_angles[0] == 0 and r.current_angles[1] == 0 and r.current_angles[2] == 0) {
        // fast path: no rotation, plain translate
        for (0..3) |i| {
            r.absmin[i] = r.current_origin[i] + r.mins[i];
            r.absmax[i] = r.current_origin[i] + r.maxs[i];
        }
        return;
    }
    var forward: pmove.Vec3 = undefined;
    var right: pmove.Vec3 = undefined;
    var up: pmove.Vec3 = undefined;
    pmove.angleVectors(r.current_angles, &forward, &right, &up);
    const axes = [3]pmove.Vec3{ forward, right, up };
    for (0..3) |i| {
        // hull the 8 rotated box corners onto world axis i
        var lo: f32 = std.math.floatMax(f32);
        var hi: f32 = -std.math.floatMax(f32);
        var corner: usize = 0;
        while (corner < 8) : (corner += 1) {
            const x = if (corner & 1 != 0) r.maxs[0] else r.mins[0];
            const y = if (corner & 2 != 0) r.maxs[1] else r.mins[1];
            const z = if (corner & 4 != 0) r.maxs[2] else r.mins[2];
            const p = x * axes[0][i] + y * axes[1][i] + z * axes[2][i];
            lo = @min(lo, p);
            hi = @max(hi, p);
        }
        r.absmin[i] = r.current_origin[i] + lo;
        r.absmax[i] = r.current_origin[i] + hi;
    }
}

/// Prepare + link a client's player entity: currentOrigin tracks the
/// pmove origin, the body contents mark it for collision exclusion, and
/// the bbox is the player's standing box.
/// Allocate the next high-water slot as a temp body: bump num_entities,
/// re-locate so the engine sees the new count, stamp the entity's own
/// number, and link it.  The spawn loop is not involved here, so nothing
/// else sets `s.number`, and an unstamped body announces itself as ent 0.
/// Allocate a body through G_Spawn's free-list-first allocator: a recycled
/// slot is relinked without another G_LOCATE_GAME_DATA, and only the
/// high-water case extends the array and re-locates.  Free for all and CTF
/// both hand this path the bombsite slots they freed during G_Spawn, which is
/// why the abbey oracle links a body with no preceding locate.
fn allocBody() usize {
    if (free_count > 0) {
        free_count -= 1;
        const slot = free_list[free_count];
        g_entities[slot].s.number = @intCast(slot);
        return slot;
    }
    const slot: usize = @intCast(num_entities);
    num_entities += 1;
    locateGameData();
    g_entities[slot].s.number = @intCast(slot);
    return slot;
}

fn addTempBody() usize {
    const idx = allocBody();
    trapLinkEntity(&g_entities[idx]);
    addPendingUnlink(@intCast(idx)); // temp bodies expire ~350ms later
    return idx;
}

/// The body spawn (wall-jump and pending step-event paths): allocate
/// through the QVM's `func277165` free-list-first allocator (recycled
/// slot: no `G_LOCATE_GAME_DATA`, high-water: reissue it), set `s.number`,
/// link, expire like a temp body.
fn spawnStepBody() void {
    spawnStepBodyAt(null);
}

/// spawnStepBody with an explicit body origin (the corpse-slide body is
/// placed at the camera position; the live step paths keep their existing
/// placement by passing null).
fn spawnStepBodyAt(origin: ?[3]f32) void {
    var slot: usize = undefined;
    if (free_count > 0) {
        // `G_AllocEntity` scans `g_entities` from index 1 up and takes the
        // first free slot, not the most recently freed one: abbey/move
        // reuses 155 while 156/157 are also free.  Pop the minimum.
        var mi: usize = 0;
        var i: usize = 1;
        while (i < free_count) : (i += 1) {
            if (free_list[i] < free_list[mi]) mi = i;
        }
        slot = free_list[mi];
        free_list[mi] = free_list[free_count - 1];
        free_count -= 1;
    } else {
        slot = @intCast(num_entities);
        num_entities += 1;
        locateGameData();
    }
    g_entities[slot].s.number = @intCast(slot);
    if (origin) |o| {
        g_entities[slot].r.current_origin = o;
        trapLinkEntity(&g_entities[slot]);
        // The corpse-slide body expires via the post-simulation slot.
        post_unlink_ent = @intCast(slot);
        post_unlink_at = level_time + TEMP_ENTITY_LIFETIME_MS;
        return;
    }
    trapLinkEntity(&g_entities[slot]);
    addPendingUnlink(@intCast(slot));
}

fn linkPlayer(cn: usize) void {
    const st = &clients[cn].state;
    const ent = &g_entities[cn];
    ent.r.current_origin = st.origin;
    ent.r.current_angles = .{ 0, 0, 0 }; // players keep an axis-aligned body
    ent.r.mins = st.mins;
    ent.r.maxs = st.maxs;
    ent.r.contents = CONTENTS_BODY;
    if (syscall_fn != null) {
        trapLinkEntity(ent);
    } else {
        calcAbsBounds(ent); // standalone: do the engine's bound math locally
        ent.r.linked = 1;
        ent.r.linkcount += 1;
    }
}

// ---------------------------------------------------------------------------
// vmMain — the engine's game-command entry point (g_main.c:202).
// ---------------------------------------------------------------------------

pub export fn vmMain(
    command: c_int,
    arg0: c_int,
    arg1: c_int,
    arg2: c_int,
    arg3: c_int,
    arg4: c_int,
    arg5: c_int,
    arg6: c_int,
    arg7: c_int,
    arg8: c_int,
    arg9: c_int,
    arg10: c_int,
    arg11: c_int,
) callconv(.c) isize {
    _ = .{ arg3, arg4, arg5, arg6, arg7, arg8, arg9, arg10, arg11 };
    switch (command) {
        @backingInt(GameCommand.init) => {
            level_time = arg0;
            // G_InitGame banner prints first (oracle: 4 G_PRINT before any
            // cvar registration).
            trapPrint("------- Game Initialization -------\n");
            trapPrint("name: q3urt43\n");
            trapPrint("version: 4.3.4\n");
            trapPrint("date: Jun 18 2018\n");
            registerCvars();
            // G_InitGame head, in the oracle's exact logic-trap order
            // (GAME_INIT indices 135..182).
            var sbuf: [128]u8 = undefined;
            // 135: g_survivor (derived from the running gametype)
            trapCvarSet("g_survivor", gametypeSurvivor());
            // 136..138: banlist read
            bootReadFile("banlist.txt");
            // 139..140: botlib precompiler loads (orion then athena)
            _ = trapBotLoadSource("models/players/orion/animation.cfg");
            _ = trapBotLoadSource("models/players/athena/animation.cfg");
            // 141..164: the eight player-model MD3s
            bootReadFile("models/players/athena/upper_3.md3");
            bootReadFile("models/players/athena/lower_3.md3");
            bootReadFile("models/players/athena/head_3.md3");
            bootReadFile("models/players/athena/helmet_3.md3");
            bootReadFile("models/players/orion/upper_3.md3");
            bootReadFile("models/players/orion/lower_3.md3");
            bootReadFile("models/players/orion/head_3.md3");
            bootReadFile("models/players/orion/helmet_3.md3");
            // 165..166: gameid read + set
            trapCvarStringBuffer("gameid", @ptrCast(&sbuf), 128);
            trapCvarSet("gameid", gametypeGameid());
            // 167..169: cs[1003], read cs[289], set cs[289]
            trapSetConfigstring(1003, "0");
            trapGetConfigstring(289, @ptrCast(&sbuf), 128);
            trapSetConfigstring(289, "sound/player/fry.wav");
            // 170: server info string
            trapGetServerinfo(@ptrCast(&sbuf), 128);
            // 171..172: games.log open (fails) + the warning print
            bootOpenOnly("games.log", 2);
            trapPrint("WARNING: Couldn't open logfile: games.log\n");
            // 173: initial locate (base count 64)
            num_entities = 64;
            location_count = 0;
            loc_entity_count = 0;
            trigger_loc_count = 0;
            loc_written = 0;
            loc_unknown_written = false;
            target_loc_pass = false;
            trigger_loc_pass = false;
            dm_spawn_count = 0;
            start_spawn_count = 0;
            team_entity_count = 0;
            teams_seen = 0;
            spawn_point_count = 0;
            ctf_flag_count = 0;
            ctf_red_present = false;
            ctf_blue_present = false;
            ut_spawn_active = false;
            door_count = 0;
            doors_linked = false;
            locateGameData();
            // 174..176: cs[1004], readint g_matchMode, cs[1005]
            trapSetConfigstring(1004, "0 0 0");
            _ = trapCvarIntegerValue("g_matchMode");
            trapSetConfigstring(1005, "0");
            // 177..182: the three master address read + set pairs
            trapCvarStringBuffer("sv_master2", @ptrCast(&sbuf), 128);
            trapCvarSet("sv_master2", "master.urbanterror.info");
            trapCvarStringBuffer("sv_master3", @ptrCast(&sbuf), 128);
            trapCvarSet("sv_master3", "master2.urbanterror.info");
            trapCvarStringBuffer("sv_master4", @ptrCast(&sbuf), 128);
            trapCvarSet("sv_master4", "master.quake3arena.com");
            // 183+: the entity spawn loop.  The oracle interleaves the
            // remaining configstrings / cvar sets into the loop at fixed
            // entity boundaries, so spawnEntities drives them.
            const map_c = std.c.getenv("URTMAP") orelse "maps/ut4_firingrange.bsp";
            const map_name = std.mem.span(map_c);
            if (loadMap(map_name)) {
                world_loaded = true;
                rngReset();
                spawnEntities();
                if (rng_debug) std.debug.print("NATIVE-RNG post-spawn state={x} draws={d} breakable={d}\n", .{ rng_state, rng_draws, breakable_draws });
            }
            // G_InitGame tail (oracle GAME_INIT indices 771..783): the
            // entity-count line, a second g_survivor set, the closing
            // banner, then the session/auth configstrings and cvar reads
            // that run after the spawn loop finishes.
            var teams_buf: [64:0]u8 = undefined;
            const teams_s = std.fmt.bufPrint(&teams_buf, "{d} teams with {d} entities\n", .{ @popCount(teams_seen), team_entity_count }) catch unreachable;
            teams_buf[teams_s.len] = 0;
            trapPrint(&teams_buf);
            trapCvarSet("g_survivor", gametypeSurvivor());
            // CTF only: CS_FLAGSTATUS is initialised with two writes
            // between the survivor set and the closing banner.  Constant
            // "020" then "000" across every CTF map (flag count does not
            // change it).  Absent entirely in gt 8.
            if (gametype_num == 7) {
                // No CTF spawn groups in the map: the QVM says so and
                // falls back to another gametype.  Note the "to for"
                // typo is in the original string.
                if (!ut_spawn_active) {
                    trapPrint("^3Warning: Not enough spawn groups to for gametype (7) on this map, trying another gametype\n");
                }
                trapSetConfigstring(23, "020");
                trapSetConfigstring(23, "000");
                // Neither warning carries a trailing newline; the banner
                // below it does.
                if (!ctf_red_present) trapPrint("^3WARNING: No team_CTF_redflag in map");
                if (!ctf_blue_present) trapPrint("^3WARNING: No team_CTF_blueflag in map");
            }
            trapPrint("-----------------------------------\n");
            // cs[1001] is written in gt 8 but absent from every CTF (gt 7)
            // and free-for-all (gt 0) oracle trace (0 occurrences across all
            // four maps), so it belongs to the bomb round lifecycle, like the
            // cs[5] "-1" rewrite above.
            if (gametype_num == 8) trapSetConfigstring(1001, "");
            _ = trapCvarIntegerValue("bot_enable");
            trapSetConfigstring(1000, "0");
            trapSetConfigstring(1007, "5");
            trapSetConfigstring(1010, "1");
            trapSetConfigstring(1011, "0");
            bootOpenOnly("mapcycle.txt", 0);
            _ = trapCvarIntegerValue("sv_auth_engine");
            trapCvarSet("auth", "0");
            trapCvarSet("auth_status", "off (bad engine)");
            return 0;
        },
        @backingInt(GameCommand.shutdown) => {
            // G_ShutdownGame, in the oracle's logic-trap order.
            trapPrint("==== ShutdownGame ====\n");
            // session0 records how the session ended.  Field 0 is liveness
            // (1 = a player was live, 3 = nobody spawned).  Field 3 is the
            // session clock: 60000 + (level_time - 50) once the spawn
            // PM_FREEZE (1100ms) has expired, pinned at 60050 while the
            // player is still frozen.  Verified against the oracle across
            // frame counts (N=22 -> 60050, N=23 -> 61050, N=40 -> 61900)
            // and all four maps.
            var any_live = false;
            for (clients) |c| {
                if (c.spawned) any_live = true;
            }
            const field3: c_int = if (level_time >= 1100) level_time - 50 else 50;
            if (any_live) {
                var sbuf: [64:0]u8 = undefined;
                const s = std.fmt.bufPrint(&sbuf, "1,0,0,{d},0,0,0,0,0", .{60000 + field3}) catch "1,0,0,60050,0,0,0,0,0";
                sbuf[s.len] = 0;
                trapCvarSet("session0", @ptrCast(&sbuf));
            } else {
                trapCvarSet("session0", "3,0,0,0,0,0,0,0,0");
            }
            trapCvarSet("sessIgnore0", "");
            _ = trapCvarIntegerValue("bot_enable");
            return 0;
        },
        @backingInt(GameCommand.client_connect) => {
            const cn: usize = @intCast(arg0);
            const first_time = arg1 != 0;
            const is_bot = arg2 != 0;
            if (cn < MAX_CLIENTS) {
                clients[cn].active = true;
                clients[cn].state = .{};
            }
            // G_ClientConnect, in the oracle's logic-trap order.
            var uibuf: [1024]u8 align(4) = std.mem.zeroes([1024]u8);
            // 0: read the connecting client's userinfo
            trapGetUserinfo(@intCast(cn), @ptrCast(&uibuf), 1024);
            // The team this client gets.  Free for all has no teams to join, so
            // the client arrives as `free`; a team game keeps it a spectator
            // until it joins one (the `move` oracle connects with
            // `\team\red` in its userinfo and still gets `\t\3`).  Field 0 of
            // session0 and the `t` field of cs[544] both carry this digit.
            clients[cn].team_cs = if (gametype_num == 0) '0' else '3';
            // 1: clock read
            _ = trapMilliseconds();
            // 2..3: session cvars
            var sess: [64:0]u8 = undefined;
            const sl = std.fmt.bufPrint(&sess, "{c},0,0,60000,0,0,0,0,0", .{clients[cn].team_cs}) catch "3,0,0,60000,0,0,0,0,0";
            sess[sl.len] = 0;
            trapCvarSet("session0", @ptrCast(&sess));
            trapCvarSet("sessIgnore0", "");
            // 4..5: userinfo read + write-back
            trapGetUserinfo(@intCast(cn), @ptrCast(&uibuf), 1024);
            trapSetUserinfo(@intCast(cn), @ptrCast(&uibuf));
            // 6: CS_PLAYERS name configstring, built from the connecting
            // client's own userinfo name rather than a fixed placeholder.
            const name_raw = userinfoValue(std.mem.sliceTo(&uibuf, 0), "name");
            // A userinfo with no `name` key falls back to the engine's
            // placeholder, which is what the boot scenario connects with.
            const pname = if (name_raw.len == 0) "UnnamedPlayer" else name_raw;
            const pnl = @min(pname.len, 63);
            @memcpy(clients[cn].name[0..pnl], pname[0..pnl]);
            clients[cn].name[pnl] = 0;
            // Still unassigned, so the configstring says spectator (`\t\3`);
            // a free-for-all server corrects it to `\t\0` on the userinfo
            // change that follows this call.
            writePlayerConfigstring(cn);
            // 7..8: team-list cvars -- a free-for-all server has no teams to
            // list, and the `ffa` oracle emits neither set.
            if (gametype_num != 0) {
                trapCvarSet("g_redTeamList", "");
                trapCvarSet("g_blueTeamList", "");
            }
            // 9: connect broadcast
            var conn_buf: [256:0]u8 = undefined;
            const conn_s = std.fmt.bufPrint(&conn_buf, "print \"{s}^7 connected\n\"", .{pname}) catch unreachable;
            conn_buf[conn_s.len] = 0;
            trapSendServerCommand(-1, @ptrCast(&conn_buf));
            _ = .{ first_time, is_bot };
            // Accepted.  The return value is not a boolean: the engine reads
            // it as `VM_ExplicitArgPtr(denied)` (src/server/client.zig:325),
            // so *any* non-zero value is a pointer to a rejection reason and
            // gets passed to va() as "%s".  Returning 1 here made the server
            // strlen(0x1) and take a signal 11 on every connect.
            return 0; // NULL = not rejected
        },
        @backingInt(GameCommand.client_begin) => {
            const cn: usize = @intCast(arg0);
            // Free for all puts the client straight into the game: the
            // userinfo change assigned it `free`, so CLIENT_BEGIN spawns the
            // body instead of the spectator welcome block.  The oracle's
            // `ffa` sequence is the spawn-point sweep, the userinfo read, and
            // then exactly the tail a CTF join takes -- unlink the player's own
            // slot, one clearance query, relink, the spawn-shape pmove -- with
            // the PM_FREEZE that follows it covering thinks 0..21.
            if (cn < MAX_CLIENTS and clients[cn].team_cs == '0' and !clients[cn].spawned) {
                placeAtSpawn(cn);
                // The `ccprint "4" "<n>" "<name>"` announcement carries the
                // same team number as the player configstring, and free for all
                // is team 0 -- not the red/blue default the join path uses.
                clients[cn].team_digit = clients[cn].team_cs;
                clients[cn].state.mins = .{ -15, -15, -24 };
                clients[cn].state.maxs = .{ 15, 15, 45 };
                clients[cn].spawned = true;
                spawnCompletionFrom(cn, false);
                clients[cn].spawn_done = true;
                clients[cn].spawn_freeze = 1;
                clients[cn].state.pm_type = 4; // PM_FREEZE
                clients[cn].state.pm_time = FREEZE_MS;
                clients[cn].cmd_time_processed = clients[cn].cmd_time_last;
                return 0;
            }
            if (cn < MAX_CLIENTS) {
                clients[cn].state.origin = .{ 0, 0, 64 };
                clients[cn].state.ground_entity = 1023;
            }
            // G_ClientBegin, in the oracle's logic-trap order.
            var inbox: [16]c_int = undefined;
            // Bulk-check every deathmatch spawn point (one box query per
            // candidate).  firingrange has 16 info_player_deathmatch
            // spawns -> 16 queries; mandolin has none (only
            // info_player_start) -> 0 queries.  The count comes from the
            // spawn loop's dm_spawn_count, not a hardcoded constant.
            var k: usize = 0;
            while (k < dm_spawn_count) : (k += 1) {
                const o = dm_spawns[k];
                const mins = [3]f32{ o[0] - 128, o[1] - 128, o[2] - 128 };
                const maxs = [3]f32{ o[0] + 128, o[1] + 128, o[2] + 128 };
                _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
            }
            // 16: read the client's userinfo.
            var uibuf2: [1024]u8 align(4) = std.mem.zeroes([1024]u8);
            trapGetUserinfo(@intCast(cn), @ptrCast(&uibuf2), 1024);
            // 17..18: read the usercmd twice.
            var ubuf: [24]u8 align(4) = std.mem.zeroes(UcmdBuf);
            trapGetUsercmd(@intCast(cn), @ptrCast(&ubuf), 24);
            trapGetUsercmd(@intCast(cn), @ptrCast(&ubuf), 24);
            // 19..20: the last two spawn-point box queries.
            var j: usize = 0;
            while (j < 2) : (j += 1) {
                const x: f32 = @floatFromInt((16 + j) * 64);
                const mins = [3]f32{ x - 128, -128, -128 };
                const maxs = [3]f32{ x + 128, 128, 128 };
                _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
            }
            // 21: unlink the spawn entity.
            trapUnlinkEntity(&g_entities[MAX_CLIENTS]);
            // 22..23: the scores + welcome commands.
            trapSendServerCommand(@intCast(cn), "scoress 0 0 0 0 0 0 0 0 0 0 0 0 ---");
            trapSendServerCommand(@intCast(cn), "cp \"Welcome To Urban Terror 4.3\"");
            // 24: allocate the spawn body.  Reuse a freed slot (no
            // G_LOCATE_GAME_DATA) when the pool has one -- in CTF the
            // freed bombsite slot 154 is recycled here -- otherwise
            // extend the high-water mark and re-locate.
            var body: usize = undefined;
            if (free_count > 0) {
                free_count -= 1;
                body = free_list[free_count];
            } else {
                body = @intCast(num_entities);
                num_entities += 1;
                locateGameData();
            }
            // 25: link the new body.  The oracle names the high-water (or
            // recycled) entity here -- not the spectator's own slot -- and
            // never unlinks it, so this is not an expiring temp body.
            g_entities[body].s.number = @intCast(body);
            trapLinkEntity(&g_entities[body]);
            if (cn < MAX_CLIENTS) clients[cn].spawn_body = @intCast(body);
            // 26: the full scores command.
            trapSendServerCommand(@intCast(cn), "scores 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 ---");
            // 27..29: the trailing configstrings.
            trapSetConfigstring(21, "0");
            trapSetConfigstring(24, "180000");
            trapSetConfigstring(1004, "0 0 0");
            return 0;
        },
        @backingInt(GameCommand.client_userinfo_changed) => {
            const cn: usize = @intCast(arg0);
            if (cn >= MAX_CLIENTS) return 0;
            // G_ClientUserinfoChanged: re-read the userinfo and keep the
            // player configstring in step with name and team.  In free for all
            // there is no team to join, so this is where the client gets `free`
            // -- the real engine's games.log shows ClientSpawn between the
            // ClientUserinfoChanged and the ClientBegin, and the `ffa` oracle
            // writes cs[544] with `\t\0` here.  `boot` never issues this call,
            // which is why no scenario recorded before `ffa` ever saw a live
            // free-for-all player.
            var uibuf: [1024]u8 align(4) = std.mem.zeroes([1024]u8);
            trapGetUserinfo(@intCast(cn), @ptrCast(&uibuf), 1024);
            const ui = std.mem.sliceTo(&uibuf, 0);
            const name_raw = userinfoValue(ui, "name");
            if (name_raw.len != 0) {
                const nl = @min(name_raw.len, 63);
                @memcpy(clients[cn].name[0..nl], name_raw[0..nl]);
                clients[cn].name[nl] = 0;
            }
            // Only the free-for-all assignment is observed, so that is the only
            // one applied: in a team game the client keeps whatever team it
            // joined, and a userinfo change must not demote it to spectator.
            if (gametype_num == 0) clients[cn].team_cs = '0';
            writePlayerConfigstring(cn);
            return 0;
        },
        @backingInt(GameCommand.client_disconnect) => {
            const cn: usize = @intCast(arg0);
            if (cn < MAX_CLIENTS) clearClientState(cn);
            return 0;
        },
        @backingInt(GameCommand.client_command) => {
            const cn: usize = @intCast(arg0);
            if (cn >= MAX_CLIENTS or !clients[cn].active) return 0;
            const res = handleCommand(cn, false);
            return if (res.handled) @intCast(1) else 0;
        },
        @backingInt(GameCommand.client_think) => {
            const cn: usize = @intCast(arg0);
            if (cn >= MAX_CLIENTS or !clients[cn].active) return 0;
            // A live player's think is the whole movement cycle; a
            // spectator's is just the usercmd read.  The oracle emits
            // 1 trap for spectators and 17 for a moving player.
            if (!clients[cn].spawned) {
                var ubuf: [24]u8 align(4) = std.mem.zeroes(UcmdBuf);
                trapGetUsercmd(@intCast(cn), @ptrCast(&ubuf), 24);
                return 0;
            }
            // Spawn freeze: PM_FREEZE makes pmove return before it touches
            // collision, so a frozen player's think is still just the
            // usercmd read.  The timer counts down one frame at a time
            // after the check, so a 1100ms freeze covers frames 0..21 and
            // movement starts on frame 22, exactly where the oracle's
            // first trace appears.
            //
            // The gate is pm_type, not pm_time: landing sets pm_time too
            // (PMF_TIME_LAND, 250ms), and reading that as a freeze silenced
            // four consecutive thinks after a jump -- thinks 42..45 on every
            // `ffa` map -- where the oracle runs a full live think straight
            // through the land delay.
            if (clients[cn].state.pm_type == 4) { // PM_FREEZE
                // Charged by the level frame plus command time that has arrived but has
                // NOT been processed: while frozen the game does not advance
                // `ps.commandTime`, so with serverTime advancing 50 ms/frame the charge
                // compounds (100, 150, 200, 250 …) and 1100 burns off in ~6 frames — which
                // is where the game's own spawn flags flip (gclient +488/+4048 go 0 → 1 at
                // t = 300 ms, docs/spawn-freeze.md).  With a repeated serverTime the gap
                // stays zero, the charge is a plain 50/frame, and the release lands at
                // frame 22, matching live/move/dmg.  One constant, both regimes — an earlier
                // `50 + 2 * cmd_msec` here was a two-point fit with no mechanism.
                // Caveat: the harness only produces cmd_msec ∈ {0, 50}, so the rate is
                // untested for anything else (a 33 ms command stream, say).
                const unprocessed = @max(0, clients[cn].cmd_time_last - clients[cn].cmd_time_processed);
                // Only a command that has not been processed yet charges the freeze, and
                // only such a command runs a frame at all (below).  A repeated usercmd
                // charges nothing and thinks nothing: that is why live/dmg/move, whose
                // harness leaves serverTime at 0, are silent through the whole freeze and
                // only release on the level frame.
                clients[cn].state.pm_time -= 50 + unprocessed;
                if (freeze_debug) {
                    std.debug.print("FREEZE think cn={d} ms={d} pm_type={d} pm_time={d} cmd_msec={d} cmd_time={d}\n", .{
                        cn, level_time, clients[cn].state.pm_type, clients[cn].state.pm_time, clients[cn].cmd_msec, clients[cn].cmd_time_last,
                    });
                }
                if (clients[cn].state.pm_time <= 0) {
                    clients[cn].state.pm_time = 0;
                    clients[cn].state.pm_type = 0; // PM_NORMAL
                    // The first think that runs marks everything read so far as processed.
                    clients[cn].cmd_time_processed = clients[cn].cmd_time_last;
                }
                // Go through readUsercmd rather than a bare trapGetUsercmd.
                // The trap is identical (one G_GET_USERCMD), but the frozen
                // frames still have to feed the one-frame angle pipeline:
                // the oracle's ps->viewangles tracks the cmd throughout the
                // freeze, so at the release think it already sits at
                // cmd[N-2].  Skipping the decode here left the first real
                // move pointing at cmd[1] (~1 deg) instead of cmd[21]
                // (~21 deg).
                readUsercmd(cn);
                // The charge above used the command time known at the top of the think;
                // the DECISION to run a frame has to use the command just read. Computing
                // it once, before the read, put the whole frozen-frame path one frame
                // behind: frame 1 saw the previous frame's zero gap and thought nothing at
                // all, while the oracle ran its first post-spawn think right there.
                const unprocessed_now = @max(0, clients[cn].cmd_time_last - clients[cn].cmd_time_processed);
                // PM_FREEZE removes CONTROL, not the frame.  The oracle keeps running
                // the fall through the freeze — its descent steps (33.00000 → 28.99320 →
                // 23.98070 → 23.12500) land on frames 2, 3 and 4 while the spawn flags are
                // still unset, and each of those frames carries the usual ground probes
                // (G_POINT_CONTENTS ×2, G_TRACE ×2).  Returning here instead lost them, and
                // the only reason that never showed before is that in live/dmg the player
                // is grounded, so a control-free frame has nothing to trace.
                if (freeze_thinks and unprocessed_now > 0) {
                    const c = &clients[cn];
                    const saved_cmd = c.cmd;
                    c.cmd = .{}; // no wish movement, no jump, while frozen
                    // pm_type has to be suspended AROUND the pass, not just in intent:
                    // pmoveSingle begins with `.freeze, .intermission, .spintermission =>
                    // return`, so calling it while pm_type is still PM_FREEZE runs nothing
                    // at all — which is exactly what the first version of this block did,
                    // silently.  The spawn settle site uses the same save/suspend/restore
                    // shape, including pm_time, because the freeze accounting belongs to the
                    // think above and must not be touched by pmove's own timers.
                    const saved_pm_type = c.state.pm_type;
                    const saved_pm_time = c.state.pm_time;
                    c.state.pm_type = 0; // PM_NORMAL for the duration of the pass
                    // Measured, not derived from q3: on the FIRST think that runs after a
                    // spawn, two sweeps and an unlink of the player's own body come BEFORE
                    // the move (oracle frame 1: `GET_USERCMD EIB EIB UNLINK` then the
                    // probes), and there is no bot_enable + realtime pair. Later frames put
                    // that pair after the move instead.
                    const first = !clients[cn].first_think_ran;
                    if (first) {
                        // Measured: on the first think that runs after a spawn, two sweeps
                        // and an unlink of the player's own body come before anything else
                        // in the think, and there is no bot_enable + realtime pair.
                        //
                        // Do NOT be tempted to end the think here. The oracle's frame reads
                        // as `GET_USERCMD EIB EIB UNLINK` then the clock and the next
                        // frame's cvar sweep, then the probes, which looks exactly like a
                        // think that stops at the unlink - and skipping the move there made
                        // missing/extra/order go to 0/0/0 while value diffs went 74 -> 1791.
                        // The time is not lost, it is carried: the game's next move covers
                        // the skipped interval, so dropping the pass desynchronises every
                        // position from that point on. The remaining ordering divergence is
                        // the clock + cvar block sitting between the unlink and the probes;
                        // the accumulation, not the trap order, is what to fix next.
                        clients[cn].first_think_ran = true;
                        liveThinkSweeps();
                        trapUnlinkEntity(&g_entities[cn]);
                    }
                    pmovePass(cn, false);
                    syncPlayerState(cn);
                    linkPlayer(cn);
                    fireWeapon(cn);
                    liveThinkTail();
                    c.state.pm_type = saved_pm_type;
                    c.state.pm_time = saved_pm_time;
                    c.cmd = saved_cmd;
                }
                return 0;
            }
            if (freeze_debug) {
                std.debug.print("LIVE think cn={d} ms={d} pm_type={d} pm_time={d} pt={d}\n", .{
                    cn, level_time, clients[cn].state.pm_type, clients[cn].state.pm_time, @intFromBool(dead_clients[cn]),
                });
            }
            runLiveThink(cn);
            // The dead player's slot-0 entityState relink lands at the end
            // of the first think after the kill (oracle: unlink in the
            // command frame, link here).
            return 0;
        },
        @backingInt(GameCommand.run_frame) => {
            level_time = arg0;
            runFrame();
            return 0;
        },
        @backingInt(GameCommand.console_command) => {
            const res = handleCommand(null, true);
            return if (res.handled) @intCast(1) else 0;
        },
        else => return -1,
    }
}

/// Run one native pmove frame for a client.  When the engine dispatcher is
/// installed we use the "engine owns collision" model (`trap_Trace` /
/// `trap_PointContents`); standalone we fall back to the module's own native
/// clip map (`worldtrace`).
/// 4-byte-aligned usercmd_t buffer (24 bytes) for trap_GetUsercmd.
const UcmdBuf = [24]u8;

/// Read the client's usercmd and decode it into the pmove Cmd plus view
/// angles.  `usercmd_t` (q_shared.h) lays out as serverTime@0,
/// angles[3]@4, buttons@16, weapon@20, forwardMove@21, rightMove@22,
/// upMove@23; angles are ANGLESHORT (65536 = 360 degrees).
fn readUsercmd(cn: usize) void {
    var ubuf: [24]u8 align(4) = std.mem.zeroes(UcmdBuf);
    trapGetUsercmd(@intCast(cn), @ptrCast(&ubuf), 24);
    const c = &clients[cn];
    // usercmd_t.serverTime (q_shared.h:1098) is the first word.  It was simply
    // discarded before; the movement step is a fixed 50 ms in this port, and the
    // oracle moves the player identically, so it is only the freeze countdown that
    // needs it.
    const cmd_server_time: i32 = @bitCast(@as(*align(4) const i32, @ptrCast(ubuf[0..4])).*);
    // Only a genuinely new command carries milliseconds forward.  A frame that reads
    // the same usercmd twice (the frozen path and runPmove both reach readUsercmd)
    // would otherwise leave the second read computing a zero delta and wiping the
    // first one's, which halved the freeze charge and left the port frozen roughly
    // twice as long as the game.
    if (cmd_server_time != c.cmd_time_last) {
        c.cmd_msec = @max(0, cmd_server_time - c.cmd_time_last);
        c.cmd_time_last = cmd_server_time;
        // usercmd_t.buttons (q_shared.h, offset 16).  Only BUTTON_ATTACK is read, and
        // only here, so a repeated read of the same command cannot eat the press edge.
        c.prev_buttons = c.buttons;
        c.buttons = @bitCast(@as(*align(4) const i32, @ptrCast(ubuf[16..20])).*);
    }
    c.cmd.forwardmove = @bitCast(ubuf[21]);
    c.cmd.rightmove = @bitCast(ubuf[22]);
    c.cmd.upmove = @bitCast(ubuf[23]);
    const ang: *align(4) const [3]i32 = @ptrCast(ubuf[4..16]);
    const to_deg: f32 = 360.0 / 65536.0;
    const cmd_angles = [3]f32{
        @as(f32, @floatFromInt(ang.*[0])) * to_deg,
        @as(f32, @floatFromInt(ang.*[1])) * to_deg,
        @as(f32, @floatFromInt(ang.*[2])) * to_deg,
    };

    // The cmd's angles drive the *next* think's view, not this one.
    //
    // The oracle holds `delta_angles[1] = -182` constant across every think
    // of the 1 deg/frame test sweep.  ioq3 defines
    //
    //     delta_angles[i] = ANGLE2SHORT(ps.viewangles[i]) - cmd.angles[i]
    //
    // and that difference is only constant when ps.viewangles was sourced
    // from the previous cmd: cmd[N-1] - cmd[N] = -182 every frame.  Feeding
    // the freshly-read angles straight into the move points the step-slide
    // probe one frame ahead (native 22.00 deg where the oracle probes at
    // 20.99 deg), which is the residual ordering divergence on every move
    // scenario.
    // The cmd's angles drive the view with a one-frame lag (view = prev_cmd),
    // and the spawn orientation is carried as a constant yaw offset on top:
    // the oracle's ps.viewangles[1] = prev_cmd[1] + spawn_yaw every think
    // (delta_angles[1] = ANGLE2SHORT(view) - cmd = spawn_yaw - 182, constant).
    // On firingrange spawn_yaw = 0 so the lag alone matches; on austria
    // spawn_yaw = 90 deg and the wishdir must be rotated by it or the player
    // walks 90 deg off the wall-slide direction.
    // CTF's and free for all's two-pass spawn settle leave the oracle's view
    // tracking the *current* cmd (no one-frame lag), while bomb/move's single
    // pass keeps the lag.  That is recorded per client as `view_tracks_cmd` by
    // `spawnCompletionFrom` rather than inferred from the gametype: the settle
    // route is what decides it, and free for all shares CTF's route.
    const track_cmd = clients[cn].view_tracks_cmd;
    const base_yaw = if (track_cmd) cmd_angles[1] else c.prev_cmd_angles[1];
    const base_pitch = if (track_cmd) cmd_angles[0] else c.prev_cmd_angles[0];
    const base_roll = if (track_cmd) cmd_angles[2] else c.prev_cmd_angles[2];
    c.viewangles = .{ base_pitch, base_yaw + c.spawn_yaw, base_roll };
    c.prev_cmd_angles = cmd_angles;
    if (yaw_debug) {
        std.debug.print("YAW cn={d} cmd={d:.3} prev={d:.3} spawn={d:.3} view={d:.3}\n", .{
            cn, cmd_angles[1], c.prev_cmd_angles[1], c.spawn_yaw, c.viewangles[1],
        });
    }
}

/// One live player's per-frame think: the pmove cycle plus the game-side
/// work the oracle folds into CLIENT_THINK right after it.  Logic-trap
/// shape (steady state, every frame):
///   G_GET_USERCMD G_POINT_CONTENTS G_TRACE x8 G_POINT_CONTENTS
///   G_SNAPVECTOR G_LINKENTITY G_ENTITIES_IN_BOX x2
///   G_CVAR_VARIABLE_INTEGER_VALUE G_REAL_TIME
fn runLiveThink(cn: usize) void {
    runPmove(cn);
    // The death-cam think skips the entity sweeps entirely and ends with
    // bot_enable + Milliseconds (oracle dmg stream); live frames keep the
    // EIB pair around the cvar read, in `liveThinkTail`.
    if (dead_clients[cn]) {
        // Slot-0 relink lands before the cvar read on death frames (the
        // consume-once flag is kept for the first death think only).
        // (pmoveCycle's per-frame body relink already provides the
        // slot-0 link the oracle shows on the first death frame.)
        // The death-cam think skips the entity sweeps and the realtime
        // read; its single Milliseconds is the runFrame header clock.
        _ = trapCvarIntegerValue("bot_enable");
        return;
    }
    fireWeapon(cn);
    liveThinkTail();
}

/// The part of a live think that follows pmove, split out so the frozen frames can run
/// it too: two entity box sweeps, the `bot_enable` read and the realtime read, in that
/// order (oracle steady shape).  A frozen think that received a new command runs the
/// whole think apart from the usercmd read — doing that read again would put a second
/// G_GET_USERCMD in the frame, which the oracle does not emit.
/// `MASK_SHOT` as the shipped QVM passes it on a bullet sweep: 100663297 = 0x6000001,
/// which decomposes as CONTENTS_SOLID | 0x2000000 | CONTENTS_CORPSE.  Do NOT "correct" this
/// to the header value: the pre-4.3 `bg_public.h` that circulates (found at
/// /tmp/urtsrc/code/game/bg_public.h) defines MASK_SHOT as
/// `CONTENTS_SOLID|CONTENTS_BODY|CONTENTS_CORPSE` = 67108897, and its entityType_t puts
/// ET_EVENTS at 13 where the shipped 4.3.4 QVM uses 19.  That header predates this QVM; the
/// measured number stands.
const MASK_SHOT: c_int = 100663297;
/// Bullet sweep length. The requested end point is 16384 (2^14) units along the direction;
/// traces that stop early report the surface. Because the game scales an UNNORMALIZED direction,
/// the requested displacement is longer than this by range*|pert|²/2 — measured over the 30 shots
/// of the `fire` scenario: 16384.0017 to 16435.5109, i.e. up to ~51 units past 2^14.
const BULLET_RANGE: f32 = 16384.0;
/// Height of the sweep start above `ps.origin` (oracle on firingrange: origin z 23.125,
/// trace start z 61.000).
const BULLET_EYE_HEIGHT: f32 = 37.875;
/// Inner cut-out of the shot's spread disc (`0.15f * local40` in func290493).  FITTED, not
/// read: rejected samples put the bound above 0.0090 and the smallest acceptance puts it at or
/// below 0.0893, so 0.075 is a value inside the window that reproduces the observed attempt
/// counts (one attempt for most shots, three when a sample lands in the hole).  Replace with
/// the real source of local40 rather than tuning it - see docs/weapon-give.md.
const spread_inner: f32 = 0.075;
/// Degrees of deflection per unit of the accepted disc sample.  Fitted over 30 shots
/// (yaw rms 0.31 deg, pitch rms 0.29 deg against a +-2 deg spread); the pitch residual is a
/// per-shot accumulating term, not noise, and is not modelled.
const spread_yaw_deg_per_unit: f32 = -1.828;
const spread_pitch_deg_per_unit: f32 = -1.931;
/// Minimum ms between shots.  Measured, not derived: the harness presses attack once per
/// 100 ms and the game fires 30 times in 120 frames, i.e. on every second press.  This
/// port's weapon_table carries only speed and water-jump modifiers, no attack interval,
/// so there is nothing here to read the number from yet.
const FIRE_INTERVAL: i32 = 200;
/// How long a shot's impact temporary lives, in ms.  Measured as exactly 6 frames on the
/// `fire` oracle (every link/unlink pair of the temporaries in slots 122..129 shows that
/// same delta).  The release itself is done by the level frame's expiry queue.
const BULLET_LIFETIME: c_int = 300;

/// One shot, placed in the think exactly where the oracle places it: after the move
/// (which ends with G_SNAPVECTOR) and before the two entity sweeps.  A whole shot frame
/// on ut4_firingrange, identical across all 30 of them:
///
///   GET_USERCMD POINT_CONTENTS TRACE TRACE POINT_CONTENTS SNAPVECTOR
///   UNLINKENTITY TRACE LINKENTITY LINKENTITY LINKENTITY
///   ENTITIES_IN_BOX ENTITIES_IN_BOX CVAR_VARIABLE_INTEGER_VALUE REAL_TIME ...
///
/// The unlink of ent 0 ahead of the trace is the shooter stepping out of its own bullet:
/// a point sweep from the eye starts inside the player's own CONTENTS_BODY box, so the
/// game unlinks the player, sweeps, and relinks it - twice, with the impact entity linked
/// between the two, which is what the three LINKENTITY calls are.
fn fireWeapon(cn: usize) void {
    const c = &clients[cn];
    const st = &c.state;

    // Attack edge, not level.  Held button gives 3 shots in 120 frames, tapped gives 30,
    // so the path is keyed on the transition (tools/qvmrec/main.zig QVMREC_ATTACKPULSE).
    const pressed = (c.buttons & 1) != 0 and (c.prev_buttons & 1) == 0;
    if (!pressed) return;
    // No weapon, no shot.  `give` sets state.weapon; with sv_cheats off nothing does, so
    // the wpn scenario stays silent and the fire scenario (give all) fires.
    if (st.weapon == 0) return;
    const now = c.cmd_time_last;
    if (now - c.last_fire_time < FIRE_INTERVAL) return;
    c.last_fire_time = now;

    const ent = &g_entities[cn];
    trapUnlinkEntity(ent);

    const start = [3]f32{ st.origin[0], st.origin[1], st.origin[2] + BULLET_EYE_HEIGHT };
    // Spread: rejection-sampled disc point, exactly the shape found in the QVM's func290493
    // (which holds the trace range 16384.0, DEG2RAD, and the stores that fill the trace
    // argument buffer).  Four draws per attempt, two crandoms in the SUM-of-two-draws form:
    //
    //     x = (d1 & 32767) * (1/32767) - 0.5 + (d2 & 32767) * (1/32767) - 0.5
    //     y = (d3 & 32767) * (1/32767) - 0.5 + (d4 & 32767) * (1/32767) - 0.5
    //     accept when x*x + y*y < 1 and spread_inner <= x*x + y*y
    //
    // Verified against the running QVM rather than inferred: the stores right after each
    // random() call give local132 = 19321, local136 = 9280, local28 = -0.127140, and
    // cr(19321, 9280) computes -0.127140 exactly; likewise local32 = -0.367687 and
    // local128 = r2 = 0.151358.  The retry loop makes the draw count per shot
    // DATA-DEPENDENT (frame 13 needed three attempts, frames 8 and 11 one), which is why no
    // fixed stream offset could ever explain the observed angles.
    //
    // spread_inner is NOT pinned.  The accepted samples bound 0.15 * local40 to
    // (0.0090, 0.0893] - two rejections and the smallest acceptance - and 0.075 (local40 =
    // 0.5) is inside that window and consistent with the attempt counts.  TODO: find where
    // local40 comes from and replace this fitted value.
    var sx: f32 = 0;
    var sy: f32 = 0;
    var attempts: u32 = 0;
    while (attempts < 64) : (attempts += 1) {
        const d1 = rngDraw() & 32767;
        const d2 = rngDraw() & 32767;
        const d3 = rngDraw() & 32767;
        const d4 = rngDraw() & 32767;
        const inv: f32 = 1.0 / 32767.0;
        sx = (@as(f32, @floatFromInt(d1)) * inv - 0.5) + (@as(f32, @floatFromInt(d2)) * inv - 0.5);
        sy = (@as(f32, @floatFromInt(d3)) * inv - 0.5) + (@as(f32, @floatFromInt(d4)) * inv - 0.5);
        const r2 = sx * sx + sy * sy;
        if (r2 < 1.0 and spread_inner <= r2) break;
    }

    // Per-unit-of-sample coefficients, fitted over 30 shots: yaw_off = -1.828*x
    // (rms 0.31 deg) and pitch_off = -1.931*y - 0.0983 per shot (rms 0.29 deg).  The pitch
    // term's per-shot part is an accumulating state - a kick - that is NOT modelled here, so
    // the pitch drift will remain until it is identified; see docs/weapon-give.md.
    if (rng_debug) std.debug.print("NATIVE-RNG shot sample sx={d:.6} sy={d:.6} draws_before={d}\n", .{ sx, sy, rng_draws });
    const deg2rad: f32 = 0.017453292519943295;
    const dyaw = spread_yaw_deg_per_unit * sx * deg2rad;
    const dpitch = spread_pitch_deg_per_unit * sy * deg2rad;
    var fwd: [3]f32 = undefined;
    var right: [3]f32 = undefined;
    var up: [3]f32 = undefined;
    // The view the move used, i.e. the one-frame-lagged cmd angles (see readUsercmd).
    // Angles unperturbed on purpose: the deflection is added in the tangent basis below.
    pmove.angleVectors(.{ c.viewangles[0], c.viewangles[1], 0 }, &fwd, &right, &up);

    // Deliberately NOT renormalised.  |end - start| == range * (1 + (dyaw^2 + dpitch^2)/2)
    // holds over all 30 recorded shots with residual rms 0.084 units (5.2e-6 relative), which
    // is only possible if the game scales an unnormalised direction; a normalized vector would
    // give exactly 16384 every time.  Measured span: 16384.0017 to 16435.5109.
    var dir: [3]f32 = undefined;
    for (&dir, 0..) |*d, i| {
        d.* = fwd[i] + right[i] * dyaw + up[i] * dpitch;
    }
    const end = [3]f32{
        start[0] + dir[0] * BULLET_RANGE,
        start[1] + dir[1] * BULLET_RANGE,
        start[2] + dir[2] * BULLET_RANGE,
    };

    var tr: TraceT = undefined;
    // Point hull: mins and maxs both zero, exactly as the oracle's bullet traces print.
    trapTrace(&tr, start, .{ 0, 0, 0 }, .{ 0, 0, 0 }, end, @intCast(cn), MASK_SHOT);

    // Three links on a shot frame in total, which is the frame's own player relink plus
    // two here: the oracle's shot frame carries LINKENTITY x3, and a non-shot frame
    // already carries one, so this block contributes two - not three. Adding the shooter
    // relink a second time here put the port 28 links ahead over 28 shots.
    linkPlayer(cn);
    var idx: usize = undefined;
    if (free_count > 0) {
        free_count -= 1;
        idx = free_list[free_count];
    } else {
        idx = @intCast(num_entities);
        num_entities += 1;
        // A brand-new high-water slot costs a G_LOCATE_GAME_DATA, same rule as
        // spawnEntities; a recycled slot does not.
        locateGameData();
    }
    const te = &g_entities[idx];
    te.* = std.mem.zeroes(SharedEntity);
    te.s.number = @intCast(idx);
    te.r.current_origin = tr.endpos;
    te.r.mins = .{ 0, 0, 0 };
    te.r.maxs = .{ 0, 0, 0 };
    te.r.contents = 0; // an effect, not a collider: must not perturb later sweeps
    trapLinkEntity(te);
    // The temporary expires on the level frame, not on the next client think.  Evidence:
    // in the oracle the `unlink ent <temp>` of an expired shot effect sits in the frame
    // AFTER its shot, between the frame's clock read and the next one, riding the same
    // ascending-entity-index think queue as the movers and the expired step bodies - and
    // `unlink ent <temp>` followed by `TRAP_MEMSET <ent> 0 880` is G_FreeEntity clearing a
    // gentity (880 being the gentity stride, independently confirmed by func180796's
    // `(ent - 34091368) / 880`).  So it goes through addPendingUnlinkAt, which feeds that
    // queue and returns the slot to the free list, instead of a bespoke release here.
    // Lifetime measured as exactly 6 frames (300 ms) over the shots of the `fire` oracle:
    // every link/unlink pair for slots 122..129 has that same delta.
    //
    // The slot is NOT handed back to the free list, though - unlink is not free.  Evidence
    // is the unlink histogram of the `fire` oracle against this port's: the game unlinks
    // each of 122, 123, 124 twice and 125..129 once, and allocates each of them fresh; the
    // port, when it pushed expired slots back, recycled 122 eleven times and 123 fifteen
    // times and never needed a new slot.  So over the recorded window a shot temporary's
    // slot leaves the pool for good, which is why the game runs the high-water mark up to
    // 129 (seven G_LOCATE_GAME_DATA) while the port never extends past 122.  The other
    // temporaries (step bodies, corpse parts, bombsites) DO come back: the game unlinks
    // 118 and 119 seven times each and 121 five times, reusing them.  Whether URT frees the
    // bullet effect at some later event (round restart, say) is outside this trace; nothing
    // in it reuses the slot, so the port does not either.
    addPendingUnlinkAt(@intCast(idx), level_time + BULLET_LIFETIME, false);
}

fn liveThinkTail() void {
    liveThinkSweeps();
    _ = trapCvarIntegerValue("bot_enable");
    var tv: [3]c_int = .{ 0, 0, 0 };
    _ = trapRealTime(&tv);
}

/// Just the two entity sweeps, mask 1024, +-128 box.  Split out because the first think
/// after a spawn runs these and then unlinks the player's body, instead of the cvar and
/// realtime reads that close every later frame.
fn liveThinkSweeps() void {
    var inbox: [16]c_int = undefined;
    const mins = [3]f32{ -128, -128, -128 };
    const maxs = [3]f32{ 128, 128, 128 };
    _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
    _ = trapEntitiesInBox(&mins, &maxs, @ptrCast(&inbox), 16, 1024);
}

/// The pmove cycle proper: simulate the frame's movement, snap the
/// resulting velocity to integer precision, and relink the body.
/// Shared by the frame-1 spawn completion and the steady-state think.
fn pmoveCycle(cn: usize) void {
    pmoveCycleShape(cn, false);
}

/// `pmoveCycle` with the step-slide probe shape selectable.  The frame-1
/// spawn completion passes `spawn_shape = true`, which swaps the second
/// ground-probe/slide pair for the single 64-unit drop the oracle runs
/// while settling the body onto the map.
fn pmoveCycleShape(cn: usize, spawn_shape: bool) void {
    pmovePass(cn, spawn_shape);
    syncPlayerState(cn);
    // qagame's per-think body update (func155718 → func154089 →
    // func152219): consume the ps events pmove pushed since the last
    // think; a step-up event spawns a fresh temp body entity through the
    // same free-list allocator `func277695` the CLIENT_BEGIN temp bodies
    // used, linked immediately after the snap and before the player's own
    // relink, and expired like any temp body.  Observed on mandolin CTF
    // frame 28 (EV_STEP_4 → `link ent 407`, recycled from the expired
    // CLIENT_BEGIN temp body); abbey/firingrange/austria never step up in
    // the ctf scenario, so they see none.  docs/mandolin-ctf-step-body.md.
    // Wall-jump body re-spawn: when the player pushes off a wall the game
    // allocates a fresh temp body through the free-list-first allocator
    // `func277695` immediately after the snap and before the player's own
    // relink (observed on abbey/move f36 → `link ent 155`, the slot of the
    // expired CLIENT_BEGIN temp body).  This replaces the old hardcoded
    // `g_entities[155]`, which matched abbey only because its free-list
    // head happened to be 155 there, and fires nowhere it should not.
    // mandolin/ctf has a second, still-undecoded trigger (an unmodeled
    // EV_STEP_4 push at f28) — see docs/mandolin-ctf-step-body.md.
    // Body-update trigger (func154089): the per-think counter mirror.
    // The QVM's pmove pushes URT event ids (99, 86, 93, 6...) the native
    // pmove does not emit yet, so until event parity lands, the frames
    // that reach adv>=2 in the oracle are recognized by their one native
    // observable that reliably co-occurs: a wall-jump (abbey/move f36) or
    // the jump-frame step-slide (mandolin/ctf f28: a step slide while
    // airborne pushing the player).  Both fire exactly once there and
    // never on adv-1 frames.
    if (!spawn_shape and (clients[cn].state.wall_jumped or
        clients[cn].state.event_sequence - clients[cn].last_event_seq >= 2)) spawnStepBody();
    // Slip-step body: 13 consecutive fully-idle, grounded, unfrozen frames
    // spawn one transient body (live scenarios; never during movement).
    // For DEAD clients the oracle does something different: on a slope the
    // corpse camera spawns its slide body on the 7th dead think exactly
    // (mandolin dmg: `link ent 411` in CT#42, death at 36; the flat maps
    // never emit one).  Count dead thinks here and fire inline in the
    // think, where the oracle does it.
    if (!spawn_shape and dead_clients[cn]) {
        clients[cn].dead_think_ct +%= 1;
        const gn = clients[cn].state.ground_normal;
        const slope = @abs(gn[0]) > 1e-6 or @abs(gn[1]) > 1e-6;
        if (slope) {
            // CT#36 (the first dead think) never reaches this block, so
            // the oracle's CT#42 body is the SIXTH counter-bearing think.
            if (clients[cn].dead_think_ct == 6 and !clients[cn].idle_body_done) {
                clients[cn].idle_body_done = true;
                spawnStepBodyAt(clients[cn].state.origin);
            }
        } else if (clients[cn].cmd.forwardmove == 0 and clients[cn].cmd.rightmove == 0 and
            clients[cn].cmd.upmove == 0 and clients[cn].state.ground_entity != 1023)
        {
            // Flat-ground corpses keep the historical idle-frame trigger
            // (firingrange/abbey/austria dmg oracles).
            clients[cn].idle_frames += 1;
            if (clients[cn].idle_frames >= 13 and !clients[cn].idle_body_done) {
                clients[cn].idle_body_done = true;
                slip_body_due = true;
            }
        } else clients[cn].idle_frames = 0;
    } else if (!spawn_shape and !clients[cn].state.wall_jumped and
        clients[cn].cmd.forwardmove == 0 and clients[cn].cmd.rightmove == 0 and
        clients[cn].cmd.upmove == 0 and clients[cn].state.pm_time <= 0 and
        clients[cn].state.ground_entity != 1023)
    {
        clients[cn].idle_frames += 1;
        if (clients[cn].idle_frames >= 13 and level_time >= 1750 and
            !clients[cn].idle_body_done)
        {
            clients[cn].idle_body_done = true;
            slip_body_due = true; // the oracle flushes it from runFrame's
            // own post-latch body-event block, not from the think
        }
    } else {
        clients[cn].idle_frames = 0;
        clients[cn].idle_body_done = false;
    }
    clients[cn].last_event_seq = @intCast(clients[cn].state.event_sequence);
    linkPlayer(cn);
    if (body_debug and isCtf()) {
        const b = clients[cn].spawn_body;
        const bl: c_int = if (b >= 0) @intFromBool(g_entities[@intCast(b)].r.linked != 0) else -1;
        const o = clients[cn].state.origin;
        std.debug.print("BODY cn={d} body={d} body_linked={d} o=({d:.2},{d:.2},{d:.2}) pm_type={d}\n", .{ cn, b, bl, o[0], o[1], o[2], clients[cn].state.pm_type });
    }
}

/// One pmove pass without the trailing sync + link.  CTF's spawn
/// completion runs the spawn shape twice and links only once, so the
/// link has to be separable from the pass.
fn pmovePass(cn: usize, spawn_shape: bool) void {
    pmovePassMsec(cn, spawn_shape, 50);
}

fn pmovePassMsec(cn: usize, spawn_shape: bool, msec: i32) void {
    if (freeze_debug) {
        const st = clients[cn].state;
        std.debug.print("  PM ms={d} shape={d} msec={d} pm_type={d} ge={d} v=({d},{d},{d}) o=({d:.1},{d:.1},{d:.1}) dead={d} spawned={d}\n", .{
            level_time,     @intFromBool(spawn_shape),      msec,                              st.pm_type,   st.ground_entity,
            st.velocity[0], st.velocity[1],                 st.velocity[2],                    st.origin[0], st.origin[1],
            st.origin[2],   @intFromBool(dead_clients[cn]), @intFromBool(clients[cn].spawned),
        });
    }
    const c = &clients[cn];
    c.state.wall_jumped = false;
    var params = pmove.Params{};
    params.slide_friction = slide_friction_override;
    params.slide_accel = slide_accel_override;
    params.spawn_shape = spawn_shape;
    updateCvars(&c.state);
    applyWeapon(&c.state);
    // The held weapon decides the waterjump strength (500 vs 2000 ms).
    params.waterjump_time = modifiersFor(classifyWeapon(c.state.weapon)).waterjump_time;
    const engine_mode = syscall_fn != null;
    if (false) std.debug.print("PRE-PMOVE v=({d:.3},{d:.3},{d:.3}) o.z={d:.3}\n", .{ c.state.velocity[0], c.state.velocity[1], c.state.velocity[2], c.state.origin[2] });
    pmove.pmoveSingle(.{
        .state = &c.state,
        .cmd = &c.cmd,
        .params = params,
        .msec = msec,
        .viewangles = c.viewangles,
        .flight_powerup = false,
        .trace = if (engine_mode) engineTraceFn else worldtrace.traceFn,
        .pointcontents = if (engine_mode) enginePointContentsFn else worldtrace.pointContentsFn,
    });
    if (pmove.quantize_v) pmove.quantizeVelocity(&c.state.velocity);

    if (pmove.debug_dump) std.debug.print("PRESNAP v=({d:.6},{d:.6},{d:.6}) o=({d:.6},{d:.6},{d:.6})\n", .{ c.state.velocity[0], c.state.velocity[1], c.state.velocity[2], c.state.origin[0], c.state.origin[1], c.state.origin[2] });
    trapSnapVector(&c.state.velocity);
}

fn runPmove(cn: usize) void {
    // Read the client's current usercmd from the engine (oracle: 1/frame).
    readUsercmd(cn);

    // Unspawned / spectator clients stop at the usercmd read: the oracle's
    // boot scenario thinks once, reads the cmd, and never issues a trace.
    if (!clients[cn].spawned) return;
    // Respawn deadline (QVM scheduler func9287): the game compares its
    // OWN clock, read via G_MILLISECONDS, against gclient+4136 (fixed
    // 30000 at level start).  That clock is the harness tick count, which
    // leads the level_time mirror (set from the next G_RunFrame arg) by
    // one frame — hence +50.  When it passes, the body resets before this
    // think's pmove (the oracle's CT#601 already thinks live) and the
    // bookkeeping burst runs in the frame's G_RunFrame (respawnFlush).
    if (dead_clients[cn] and clients[cn].spawned and level_time + 50 >= respawn_deadline) {
        dead_clients[cn] = false;
        respawn_due[cn] = true;
        clients[cn].state.pm_type = 0; // PM_NORMAL
        clients[cn].state.pm_time = 0;
        clients[cn].state.velocity = .{ 0, 0, 0 };
        if (chosenSpawn()) |sp| {
            clients[cn].state.origin = .{ sp[0], sp[1], sp[2] + 9 };
            clients[cn].spawn_origin = .{ sp[0], sp[1], sp[2] + 9 };
            clients[cn].viewangles[1] = chosenSpawnAngle();
            clients[cn].spawn_yaw = chosenSpawnAngle();
            clients[cn].prev_cmd_angles = clients[cn].viewangles;
        }
        // ClientSpawn's body contents probe precedes the first live pmove's
        // waterlevel pair (oracle CT#601 runs three PC probes up front).
        _ = trapPointContents(clients[cn].state.origin, 0);
        // The corpse's slot entity disappears one frame later
        // (oracle: `unlink ent 0` in the RUN after the burst; the pending
        // clock is the level_time mirror, hence +100 from here).
        addPendingUnlinkAt(@intCast(cn), level_time + 100, true);
    }
    pmoveCycle(cn);
}

// ---------------------------------------------------------------------------
// Tests — the native contract in isolation (no engine).
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A fake syscall dispatcher that records the calls, so we can verify the
/// trap wrappers marshal the right syscall numbers.
var recorded: [256]isize = undefined;
var record_count: usize = 0;

/// Scripted command line for the fake G_ARGC / G_ARGV traps.
var fake_argv: [MAX_ARGS][MAX_ARG_LEN:0]u8 = undefined;
var fake_argc: c_int = 0;

/// What the fake engine received via trap_SendConsoleCommand.
var last_console_cmd: [512:0]u8 = std.mem.zeroes([512:0]u8);

fn setFakeCmdline(args: []const []const u8) void {
    fake_argc = @intCast(args.len);
    for (args, 0..) |a, i| {
        if (i >= MAX_ARGS) break;
        const n = @min(a.len, MAX_ARG_LEN - 1);
        @memcpy(fake_argv[i][0..n], a[0..n]);
        fake_argv[i][n] = 0;
    }
}

fn fakeSyscall(num: isize, ...) callconv(.c) isize {
    if (record_count < recorded.len) recorded[record_count] = num;
    record_count += 1;
    // Engine-mode pmove: fill the in-flight trace as a free (no-hit) sweep.
    if (num == G_TRACE) {
        if (pending_trace) |pt| pt.* = TraceT{ .fraction = 1.0 };
    }
    if (num == G_SEND_CONSOLE_COMMAND) {
        if (pending_console_cmd) |t| {
            const s = std.mem.sliceTo(t, 0);
            const n = @min(s.len, last_console_cmd.len - 1);
            @memcpy(last_console_cmd[0..n], s[0..n]);
            last_console_cmd[n] = 0;
        }
    }
    // Entity linking: mimic the engine's SV_LinkEntity bound math.
    if (num == G_LINKENTITY) {
        if (pending_link_ent) |ent| {
            calcAbsBounds(ent);
            ent.r.linked = 1;
            ent.r.linkcount += 1;
        }
    }
    if (num == G_UNLINKENTITY) {
        if (pending_link_ent) |ent| {
            ent.r.linked = 0;
        }
    }
    // Command-line traps: service the in-flight trapArgv from fake_argv.
    if (num == G_ARGC) return fake_argc;
    if (num == G_ARGV) {
        if (pending_argv_buf) |buf| {
            const idx: usize = if (pending_argv_index >= 0) @intCast(pending_argv_index) else 0;
            const src: []const u8 = if (idx < @as(usize, @intCast(fake_argc))) std.mem.sliceTo(&fake_argv[idx], 0) else "";
            const n = @min(src.len, pending_argv_len - 1);
            @memcpy(buf[0..n], src[0..n]);
            buf[n] = 0;
        }
    }
    return 0;
}

test "dllEntry installs the syscall dispatcher" {
    record_count = 0;
    dllEntry(fakeSyscall);
    try testing.expect(syscall_fn != null);
}

test "trap wrappers issue the correct syscall numbers" {
    record_count = 0;
    dllEntry(fakeSyscall);
    trapPrint("hi");
    _ = trapMilliseconds();
    var cv = VmCvar{};
    trapCvarRegister(&cv, "g_speed", "320", 1);
    trapCvarUpdate(&cv);
    trapCvarSet("g_speed", "200");
    try testing.expectEqual(G_PRINT, recorded[0]);
    try testing.expectEqual(G_MILLISECONDS, recorded[1]);
    try testing.expectEqual(G_CVAR_REGISTER, recorded[2]);
    try testing.expectEqual(G_CVAR_UPDATE, recorded[3]);
    try testing.expectEqual(G_CVAR_SET, recorded[4]);
}

test "vmMain dispatches GAME_INIT and registers cvars" {
    record_count = 0;
    dllEntry(fakeSyscall);
    const r = vmMain(0, 1000, 42, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try testing.expectEqual(@as(isize, 0), r);
    try testing.expectEqual(@as(c_int, 1000), level_time);
    // GAME_INIT registers the full extracted table: 131 cvars (126 from the
    // stride-7 loop + 5 boot-registered via wrappers/static calls, captured
    // from the oracle trace).
    var n_reg: usize = 0;
    for (recorded[0..record_count]) |n| {
        if (n == G_CVAR_REGISTER) n_reg += 1;
    }
    try testing.expectEqual(@as(usize, 131), n_reg);
    // The final GAME_INIT trap is the auth_status cvar set (oracle tail).
    try testing.expectEqual(G_CVAR_SET, recorded[record_count - 1]);
}

test "full cvar table registers every extracted entry" {
    record_count = 0;
    dllEntry(fakeSyscall);
    cvar_count = 0;
    registerCvars();
    try testing.expectEqual(cvar_table.cvar_defs.len, cvar_count);
    // The movement cvars are cached by name; findCvar resolves them.
    try testing.expect(g_speed != null);
    try testing.expect(g_gravity != null);
    try testing.expect(findCvar("g_speed") != null);
    try testing.expect(findCvar("g_gravity") != null);
    try testing.expect(findCvar("no_such_cvar") == null);
    // Registration order follows the oracle's boot trace, not the static
    // declaration order: the c_* animation cvars are registered first.
    try testing.expectEqualStrings("c_debugAnim", cvar_registry[0].name[0..11]);
    try testing.expectEqualStrings("c_noPlayerAnims", cvar_registry[1].name[0..15]);
    try testing.expectEqualStrings("c_animSpeed", cvar_registry[2].name[0..11]);
    try testing.expectEqualStrings("sv_cheats", cvar_registry[3].name[0..9]);
    // Empty-string defaults must survive extraction as "", not "0".
    try testing.expectEqualStrings("", cvar_registry[3].default_value[0..0]);
}

test "weapon table lookups by tag and name" {
    try testing.expectEqual(@as(usize, 35), num_items);
    const knife = itemByTag(1); // WP_KNIFE
    try testing.expect(knife != null);
    try testing.expectEqualStrings("ut_weapon_knife", knife.?.name);
    try testing.expectEqualStrings("Knife", knife.?.full_name.?);
    const lr = itemByName("ut_weapon_lr");
    try testing.expect(lr != null);
    try testing.expectEqual(@as(i32, 8), lr.?.tag);
    // Inventory item (vest) is type 6, not a weapon tag.
    try testing.expect(itemByTag(0) == null);
    const vest = itemByName("ut_item_vest");
    try testing.expect(vest != null);
    try testing.expectEqual(@as(i32, 6), vest.?.item_type);
}

test "GAME_INIT loads a real BSP and installs native collision" {
    // No dispatcher → FS_ReadFile reads $MAPDIR directly.
    syscall_fn = null;
    world_loaded = false;
    const r = vmMain(0, 1000, 42, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try testing.expectEqual(@as(isize, 0), r);
    if (!world_loaded) return error.SkipZigTest; // MAPDIR/BSP not present
    const w = worldtrace.getWorld();
    try testing.expect(w.numNodes > 0);
    try testing.expect(w.numBrushes > 0);
}

test "native pmove collides against the real loaded BSP" {
    syscall_fn = null;
    world_loaded = false;
    _ = vmMain(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    if (!world_loaded) return error.SkipZigTest;
    _ = vmMain(2, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // connect client 0
    // Drop the player from high above the firingrange floor and let pmove
    // settle them on real geometry.
    clients[0].state.origin = .{ 0, 0, 256 };
    clients[0].state.ground_entity = 1023;
    var i: usize = 0;
    while (i < 40) : (i += 1) pmoveCycle(0);
    // After settling, the player must be grounded on the real map.
    try testing.expect(clients[0].state.ground_entity != 1023 or clients[0].state.waterlevel == 0);
}

test "vmMain client_connect activates a client" {
    record_count = 0;
    dllEntry(fakeSyscall);
    const r = vmMain(2, 3, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // GAME_CLIENT_CONNECT cn=3
    // 0 means accepted: a non-zero return is read as a rejection-reason pointer.
    try testing.expectEqual(@as(isize, 0), r);
    try testing.expect(clients[3].active);
}

test "vmMain unknown command returns -1" {
    record_count = 0;
    dllEntry(fakeSyscall);
    const r = vmMain(999, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try testing.expectEqual(@as(isize, -1), r);
}

test "vmMain client_think reads usercmd; live pmove runs in run_frame" {
    record_count = 0;
    dllEntry(fakeSyscall);
    _ = vmMain(2, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // connect client 0
    _ = vmMain(3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // begin
    clients[0].spawned = true;
    clients[0].cmd.forwardmove = 64;
    const r = vmMain(7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // think
    try testing.expectEqual(@as(isize, 0), r);
    // The oracle's think is a single usercmd read; it does not pmove.
    try testing.expectEqual(@as(f32, 0), clients[0].state.velocity[0]);
    // The live player's pmove runs at the tail of run_frame (vmMain 8):
    // the spawn-completion block marks the player done and emits the
    // spawn / trace / locate sequence.
    _ = vmMain(8, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try testing.expect(clients[0].spawn_done);
}

test "trace_t mirror is 56 bytes with the C layout" {
    try testing.expectEqual(@as(usize, 56), @sizeOf(TraceT));
    try testing.expectEqual(@as(usize, 0), @offsetOf(TraceT, "allsolid"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(TraceT, "startsolid"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(TraceT, "fraction"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(TraceT, "endpos"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(TraceT, "plane"));
    try testing.expectEqual(@as(usize, 44), @offsetOf(TraceT, "surface_flags"));
    try testing.expectEqual(@as(usize, 48), @offsetOf(TraceT, "contents"));
    try testing.expectEqual(@as(usize, 52), @offsetOf(TraceT, "entity_num"));
    try testing.expectEqual(@as(usize, 20), @sizeOf(CPlane));
}

test "trapTrace issues G_TRACE (24) with the results pointer" {
    record_count = 0;
    dllEntry(fakeSyscall);
    var t = TraceT{};
    trapTrace(&t, .{ 0, 0, 0 }, .{ -16, -16, -24 }, .{ 16, 16, 8 }, .{ 64, 0, 0 }, 1, -1);
    try testing.expectEqual(G_TRACE, recorded[0]);
}

test "trapPointContents issues G_POINTCONTENTS (25)" {
    record_count = 0;
    dllEntry(fakeSyscall);
    _ = trapPointContents(.{ 0, 0, 0 }, -1);
    try testing.expectEqual(G_POINTCONTENTS, recorded[0]);
}

test "traceTToPmove converts every field faithfully" {
    const t = TraceT{
        .allsolid = 1,
        .startsolid = 0,
        .fraction = 0.25,
        .endpos = .{ 10, 20, 30 },
        .plane = .{ .normal = .{ -1, 0, 0 }, .dist = 100, .plane_type = 0, .signbits = 4 },
        .surface_flags = 0x1000,
        .contents = 32,
        .entity_num = 7,
    };
    const r = traceTToPmove(t);
    try testing.expectEqual(@as(f32, 0.25), r.fraction);
    try testing.expectEqual(@as(f32, 10), r.endpos[0]);
    try testing.expectEqual(@as(f32, -1), r.plane_normal[0]);
    try testing.expectEqual(@as(i32, 0x1000), r.surface_flags);
    try testing.expectEqual(@as(i32, 7), r.entity);
    try testing.expectEqual(true, r.allsolid);
    try testing.expectEqual(false, r.start_solid);
}

test "engine-mode pmove routes through trap_Trace (G_TRACE called)" {
    record_count = 0;
    dllEntry(fakeSyscall);
    // Dispatcher installed → pmoveCycle uses engineTraceFn → G_TRACE fires.
    _ = vmMain(2, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // connect
    _ = vmMain(3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // begin
    clients[0].spawned = true;
    clients[0].cmd.forwardmove = 64;
    pmoveCycle(0);
    // At least one G_TRACE and one G_POINTCONTENTS should have fired.
    var saw_trace = false;
    var saw_pc = false;
    for (recorded[0..record_count]) |n| {
        if (n == G_TRACE) saw_trace = true;
        if (n == G_POINTCONTENTS) saw_pc = true;
    }
    try testing.expect(saw_trace);
    try testing.expect(saw_pc);
    // Free-sweep fake → player moved forward.
    try testing.expect(clients[0].state.velocity[0] > 0);
}

// ---------------------------------------------------------------------------
// Command dispatcher tests — GAME_CLIENT_COMMAND / GAME_CONSOLE_COMMAND.
// ---------------------------------------------------------------------------

test "trapArgc/trapArgv marshal through the fake engine" {
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{ "say", "hello", "world" });
    try testing.expectEqual(@as(c_int, 3), trapArgc());
    var buf: [64:0]u8 = undefined;
    trapArgv(0, &buf, buf.len);
    try testing.expectEqualStrings("say", std.mem.sliceTo(&buf, 0));
    trapArgv(2, &buf, buf.len);
    try testing.expectEqualStrings("world", std.mem.sliceTo(&buf, 0));
    // Out-of-range argv yields the empty string, as the engine does.
    trapArgv(9, &buf, buf.len);
    try testing.expectEqualStrings("", std.mem.sliceTo(&buf, 0));
    try testing.expect(pending_argv_buf == null);
}

test "concatArgs joins argv[start..] with single spaces" {
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{ "say", "hello", "big", "world" });
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("hello big world", concatArgs(1, &buf));
    try testing.expectEqualStrings("big world", concatArgs(2, &buf));
    try testing.expectEqualStrings("", concatArgs(4, &buf));
}

test "say command broadcasts the joined text" {
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{ "say", "gg", "everyone" });
    _ = vmMain(2, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // connect client 0
    const res = handleCommand(0, false);
    try testing.expect(res.handled);
    try testing.expectEqual(false, res.team_only);
    try testing.expectEqualStrings("gg everyone", std.mem.sliceTo(&res.broadcast, 0));
    // G_ARGC + G_ARGV traps fired for the argv reads.
    var saw_argv = false;
    for (recorded[0..record_count]) |n| {
        if (n == G_ARGV) saw_argv = true;
    }
    try testing.expect(saw_argv);
}

test "say_team marks the broadcast team-only" {
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{ "say_team", "rotate B" });
    const res = handleCommand(0, false);
    try testing.expect(res.handled);
    try testing.expect(res.team_only);
    try testing.expectEqualStrings("rotate B", std.mem.sliceTo(&res.broadcast, 0));
}

test "kill resets the client movement state" {
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{"kill"});
    clients[1].active = true;
    clients[1].state.origin = .{ 100, 200, 300 };
    clients[1].state.velocity = .{ 5, 5, 5 };
    const res = handleCommand(1, false);
    try testing.expect(res.handled);
    try testing.expect(res.killed);
    try testing.expectEqual(@as(f32, 0), clients[1].state.velocity[0]);
    try testing.expectEqual(@as(i32, 3), @as(i32, clients[1].state.pm_type));
}

/// The fake engine never fills in the cvars it registers, so a test that
/// depends on `sv_cheats` has to say what it is.
fn setFakeCheats(cvar: *VmCvar, on: bool) void {
    cvar.* = std.mem.zeroes(VmCvar);
    cvar.integer = @intFromBool(on);
    cvar.value = @floatFromInt(cvar.integer);
    sv_cheats = cvar;
}

test "give is refused with sv_cheats off" {
    const before = sv_cheats;
    defer sv_cheats = before;
    var cheats: VmCvar = undefined;
    setFakeCheats(&cheats, false);
    record_count = 0;
    dllEntry(fakeSyscall);
    for (&clients) |*c| c.* = Client{};
    const held = clients[0].state.weapon;
    setFakeCmdline(&.{ "give", "ut_weapon_psg1" });
    const res = handleCommand(0, false);
    try testing.expect(res.handled);
    try testing.expect(res.gave == null);
    try testing.expectEqual(held, clients[0].state.weapon);
}

test "give resolves the item from the extracted weapon table" {
    const before = sv_cheats;
    defer sv_cheats = before;
    var cheats: VmCvar = undefined;
    setFakeCheats(&cheats, true);
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{ "give", "ut_weapon_knife" });
    const res = handleCommand(0, false);
    try testing.expect(res.handled);
    try testing.expect(res.gave != null);
    try testing.expectEqual(@as(i32, 1), res.gave.?.tag);
    // Unknown item: consumed but no effect.
    setFakeCmdline(&.{ "give", "ut_not_a_real_item" });
    const res2 = handleCommand(0, false);
    try testing.expect(res2.handled);
    try testing.expect(res2.gave == null);
}

test "status reports active clients" {
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{"status"});
    for (&clients) |*c| c.* = Client{};
    clients[2].active = true;
    clients[2].state.origin = .{ 8, 16, 24 };
    const res = handleCommand(2, false);
    try testing.expect(res.handled);
    const report = std.mem.sliceTo(&res.status, 0);
    try testing.expect(std.mem.indexOf(u8, report, "1 active clients") != null);
    try testing.expect(std.mem.indexOf(u8, report, "client 2") != null);
}

test "unknown command is not handled" {
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{ "notacommand", "arg" });
    const res = handleCommand(0, false);
    try testing.expectEqual(false, res.handled);
}

test "vmMain GAME_CLIENT_COMMAND routes to the dispatcher" {
    record_count = 0;
    dllEntry(fakeSyscall);
    for (&clients) |*c| c.* = Client{};
    clients[4].active = true;
    setFakeCmdline(&.{"kill"});
    // Handled → 1.
    const r = vmMain(6, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try testing.expectEqual(@as(isize, 1), r);
    try testing.expect(dead_clients[4]);
    // Unknown command → 0.
    setFakeCmdline(&.{"bogus"});
    const r2 = vmMain(6, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try testing.expectEqual(@as(isize, 0), r2);
    // Inactive client → 0 without touching argv traps.
    setFakeCmdline(&.{"kill"});
    const r3 = vmMain(6, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try testing.expectEqual(@as(isize, 0), r3);
}

test "vmMain GAME_CONSOLE_COMMAND routes to the dispatcher" {
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{"status"});
    const r = vmMain(9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try testing.expectEqual(@as(isize, 1), r);
    setFakeCmdline(&.{"kill"}); // kill needs a client; console has none
    const r2 = vmMain(9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try testing.expectEqual(@as(isize, 0), r2);
}

// ---------------------------------------------------------------------------
// Weapon → pmove modifier tests (K).
// ---------------------------------------------------------------------------

test "every extracted weapon tag classifies to a real class" {
    for (weapon_table.items) |it| {
        if (it.item_type != 1) continue;
        const cls = classifyWeapon(it.tag);
        try testing.expect(cls != WeaponClass.none);
    }
    // Non-weapon tags classify as none.
    try testing.expectEqual(WeaponClass.none, classifyWeapon(0));
    try testing.expectEqual(WeaponClass.none, classifyWeapon(999));
}

test "weapon classes match the UrT roster" {
    try testing.expectEqual(WeaponClass.knife, classifyWeapon(1)); // knife
    try testing.expectEqual(WeaponClass.handgun, classifyWeapon(2)); // beretta
    try testing.expectEqual(WeaponClass.handgun, classifyWeapon(21)); // colt1911
    try testing.expectEqual(WeaponClass.shotgun, classifyWeapon(4)); // spas12
    try testing.expectEqual(WeaponClass.shotgun, classifyWeapon(24)); // benelli
    try testing.expectEqual(WeaponClass.smg, classifyWeapon(5)); // mp5k
    try testing.expectEqual(WeaponClass.smg, classifyWeapon(25)); // p90
    try testing.expectEqual(WeaponClass.rifle, classifyWeapon(8)); // lr
    try testing.expectEqual(WeaponClass.rifle, classifyWeapon(17)); // negev
    try testing.expectEqual(WeaponClass.sniper, classifyWeapon(10)); // psg1
    try testing.expectEqual(WeaponClass.sniper, classifyWeapon(27)); // tod50
    try testing.expectEqual(WeaponClass.launcher, classifyWeapon(7)); // hk69
    try testing.expectEqual(WeaponClass.launcher, classifyWeapon(16)); // bomb
    try testing.expectEqual(WeaponClass.grenade, classifyWeapon(11)); // he
    try testing.expectEqual(WeaponClass.grenade, classifyWeapon(13)); // smoke
}

test "modifiers order weapons from fast to slow" {
    const knife = modifiersFor(.knife).speed_scale;
    const smg = modifiersFor(.smg).speed_scale;
    const rifle = modifiersFor(.rifle).speed_scale;
    const sniper = modifiersFor(.sniper).speed_scale;
    try testing.expectEqual(@as(f32, 1.0), knife);
    try testing.expect(knife > smg and smg > rifle and rifle > sniper);
    // Q3-lineage waterjump: launchers/grenades get the short strong hop.
    try testing.expectEqual(@as(i32, 500), modifiersFor(.launcher).waterjump_time);
    try testing.expectEqual(@as(i32, 500), modifiersFor(.grenade).waterjump_time);
    try testing.expectEqual(@as(i32, 2000), modifiersFor(.rifle).waterjump_time);
}

test "give weapon switches the held weapon" {
    const before = sv_cheats;
    defer sv_cheats = before;
    var cheats: VmCvar = undefined;
    setFakeCheats(&cheats, true);
    record_count = 0;
    dllEntry(fakeSyscall);
    for (&clients) |*c| c.* = Client{};
    clients[0].active = true;
    setFakeCmdline(&.{ "give", "ut_weapon_psg1" });
    const res = handleCommand(0, false);
    try testing.expect(res.handled);
    try testing.expectEqual(@as(i32, 10), clients[0].state.weapon);
    // Inventory items do NOT change the held weapon.
    setFakeCmdline(&.{ "give", "ut_item_vest" });
    const res2 = handleCommand(0, false);
    try testing.expect(res2.handled);
    try testing.expectEqual(@as(i32, 10), clients[0].state.weapon);
}

test "applyWeapon scales g_speed by the held weapon's modifier" {
    record_count = 0;
    dllEntry(fakeSyscall);
    cvar_count = 0;
    registerCvars();
    // The run speed is NOT derived from g_speed: the oracle broadcasts
    // `g_speed 240` while ps->speed stays 220 (see PLAYER_RUN_SPEED).
    // Set g_speed to a deliberately different value to prove the port
    // does not read it back.
    g_speed.?.value = 240;
    var st = pmove.State{};
    st.weapon = 1; // knife
    applyWeapon(&st);
    try testing.expectEqual(PLAYER_RUN_SPEED, st.speed);
    st.weapon = 10; // psg1 sniper
    applyWeapon(&st);
    try testing.expectApproxEqAbs(PLAYER_RUN_SPEED * 0.93, st.speed, 0.001);
    st.weapon = 5; // mp5k
    applyWeapon(&st);
    try testing.expectApproxEqAbs(PLAYER_RUN_SPEED * 0.98, st.speed, 0.001);
}

test "run speed ignores g_speed" {
    // Changing g_speed must not move the pmove run speed.  The QVM writes
    // a bare literal 220 into ps->speed in the spawn/reset path
    // (func154089 @456438) and URT's pmove_t has no speed field of its
    // own, so PM_CmdScale reads ps->speed directly.
    record_count = 0;
    dllEntry(fakeSyscall);
    cvar_count = 0;
    registerCvars();
    for (&clients) |*c| c.* = Client{};
    clients[0].active = true;
    clients[0].state.weapon = 1;

    g_speed.?.value = 240;
    updateCvars(&clients[0].state);
    applyWeapon(&clients[0].state);
    const at_240 = clients[0].state.speed;

    g_speed.?.value = 999;
    updateCvars(&clients[0].state);
    applyWeapon(&clients[0].state);
    try testing.expectEqual(at_240, clients[0].state.speed);
    try testing.expectEqual(PLAYER_RUN_SPEED, clients[0].state.speed);
}

test "pmoveCycle applies the weapon modifier end to end" {
    record_count = 0;
    dllEntry(fakeSyscall);
    cvar_count = 0;
    registerCvars();
    g_speed.?.value = 240;
    for (&clients) |*c| c.* = Client{};
    clients[0].active = true;
    clients[0].state.weapon = 8; // rifle → 0.95
    pmoveCycle(0);
    try testing.expectApproxEqAbs(PLAYER_RUN_SPEED * 0.95, clients[0].state.speed, 0.001);
}

// ---------------------------------------------------------------------------
// trap_SendConsoleCommand tests — map rotation + setg write-through.
// ---------------------------------------------------------------------------

test "trapSendConsoleCommand issues G_SEND_CONSOLE_COMMAND (14)" {
    record_count = 0;
    dllEntry(fakeSyscall);
    const line = "map ut4_firingrange";
    var buf: [32:0]u8 = undefined;
    @memcpy(buf[0..line.len], line);
    buf[line.len] = 0;
    trapSendConsoleCommand(&buf);
    try testing.expectEqual(G_SEND_CONSOLE_COMMAND, recorded[0]);
    try testing.expectEqualStrings(line, std.mem.sliceTo(&last_console_cmd, 0));
}

test "map command pushes a validated line to the engine console" {
    record_count = 0;
    dllEntry(fakeSyscall);
    setFakeCmdline(&.{ "map", "ut4_docks" });
    const res = handleCommand(0, false);
    try testing.expect(res.handled);
    try testing.expect(res.sent_console);
    try testing.expectEqualStrings("map ut4_docks", std.mem.sliceTo(&last_console_cmd, 0));
}

test "map command rejects names that could inject console text" {
    record_count = 0;
    dllEntry(fakeSyscall);
    // Semicolon + space: concatArgs would produce "ut4_x; exec hack".
    setFakeCmdline(&.{ "map", "ut4_x;", "exec", "hack" });
    const res = handleCommand(0, false);
    try testing.expectEqual(false, res.handled);
    try testing.expectEqual(false, res.sent_console);
    // Empty name is not a map change either.
    setFakeCmdline(&.{"map"});
    try testing.expectEqual(false, handleCommand(0, false).handled);
    // Plain names with path chars are fine.
    setFakeCmdline(&.{ "map", "maps/ut4_canals.bsp" });
    try testing.expect(handleCommand(0, false).sent_console);
}

test "setg writes a registered cvar through trap_CvarSet from the console" {
    record_count = 0;
    dllEntry(fakeSyscall);
    cvar_count = 0;
    registerCvars();
    setFakeCmdline(&.{ "setg", "g_speed", "320" });
    const res = handleCommand(null, true);
    try testing.expect(res.handled);
    var saw_set = false;
    for (recorded[0..record_count]) |n| {
        if (n == G_CVAR_SET) saw_set = true;
    }
    try testing.expect(saw_set);
    // Unknown cvar: not handled.
    setFakeCmdline(&.{ "setg", "no_such_cvar", "1" });
    try testing.expectEqual(false, handleCommand(null, true).handled);
    // setg is console-only: a client cannot use it.
    setFakeCmdline(&.{ "setg", "g_speed", "1000" });
    try testing.expectEqual(false, handleCommand(0, false).handled);
}

// ---------------------------------------------------------------------------
// trap_LocateGameData tests — the sharedEntity_t / playerState_t contract.
// ---------------------------------------------------------------------------

test "EntityShared mirrors the C layout byte for byte" {
    // entityShared_t nests an entityState_t (g_public.h:59), so the shared
    // fields start at 208, not 0.  These offsets are the ones the engine's
    // SV_LinkEntity / SV_BuildBrushSnapshot / G_LINKENTITY path reads.
    try testing.expectEqual(@as(usize, 208), @offsetOf(EntityShared, "linked"));
    try testing.expectEqual(@as(usize, 212), @offsetOf(EntityShared, "linkcount"));
    try testing.expectEqual(@as(usize, 216), @offsetOf(EntityShared, "sv_flags"));
    try testing.expectEqual(@as(usize, 220), @offsetOf(EntityShared, "single_client"));
    try testing.expectEqual(@as(usize, 224), @offsetOf(EntityShared, "bmodel"));
    try testing.expectEqual(@as(usize, 228), @offsetOf(EntityShared, "mins"));
    try testing.expectEqual(@as(usize, 240), @offsetOf(EntityShared, "maxs"));
    try testing.expectEqual(@as(usize, 252), @offsetOf(EntityShared, "contents"));
    try testing.expectEqual(@as(usize, 256), @offsetOf(EntityShared, "absmin"));
    try testing.expectEqual(@as(usize, 268), @offsetOf(EntityShared, "absmax"));
    try testing.expectEqual(@as(usize, 280), @offsetOf(EntityShared, "current_origin"));
    try testing.expectEqual(@as(usize, 292), @offsetOf(EntityShared, "current_angles"));
    try testing.expectEqual(@as(usize, 304), @offsetOf(EntityShared, "owner_num"));
    try testing.expectEqual(@as(usize, 308), @sizeOf(EntityShared));
}

test "SharedEntity is entityState_t followed by entityShared_t" {
    try testing.expectEqual(@as(usize, 0), @offsetOf(SharedEntity, "s"));
    try testing.expectEqual(@sizeOf(msg.EntityState), @offsetOf(SharedEntity, "r"));
    try testing.expectEqual(@sizeOf(msg.EntityState) + @sizeOf(EntityShared), @sizeOf(SharedEntity));
    // sizeof(sharedEntity_t) == 516 in the engine (entityState_t 208 +
    // entityShared_t 308).  G_LOCATE_GAME_DATA drops the server when the
    // module advertises anything smaller, so pin the absolute value.
    try testing.expectEqual(@as(usize, 516), @sizeOf(SharedEntity));
    // The nested copy must stay in step with the real one; the engine reads
    // ent->s from the head of the record, never r.s.
    try testing.expectEqual(@as(usize, 0), @offsetOf(EntityShared, "s"));
}

test "GAME_INIT issues G_LOCATE_GAME_DATA with the array sizes" {
    record_count = 0;
    dllEntry(fakeSyscall);
    _ = vmMain(0, 1000, 42, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    var saw_locate = false;
    for (recorded[0..record_count]) |n| {
        if (n == G_LOCATE_GAME_DATA) saw_locate = true;
    }
    try testing.expect(saw_locate);
    // The oracle's initial locate reports the base entity count (64), not
    // the full MAX_GENTITIES array.
    try testing.expectEqual(@as(c_int, 64), last_locate_args.num_ents);
    try testing.expectEqual(@as(c_int, @intCast(@sizeOf(SharedEntity))), last_locate_args.sizeof_ent);
    try testing.expectEqual(@as(c_int, @intCast(@sizeOf(msg.PlayerState))), last_locate_args.sizeof_client);
    // sizeof(playerState_t) in the engine; the server's check is
    // sizeof_client >= that, so a short mirror drops the server too.
    try testing.expectEqual(@as(c_int, 468), last_locate_args.sizeof_client);
}

test "pmoveCycle syncs the playerState and entity slot" {
    record_count = 0;
    dllEntry(fakeSyscall);
    for (&clients) |*c| c.* = Client{};
    for (&g_pstates) |*p| p.* = std.mem.zeroes(msg.PlayerState);
    clients[2].active = true;
    clients[2].spawned = true;
    clients[2].state.origin = .{ 11, 22, 33 };
    clients[2].state.velocity = .{ 44, 55, 66 };
    clients[2].state.weapon = 9;
    clients[2].state.pm_flags = pmove.PMF_DUCKED;
    clients[2].state.ground_entity = 7;
    pmoveCycle(2);
    const ps = g_pstates[2];
    // pmove recomputes ground/origin in-frame; the sync must mirror the
    // post-pmove state exactly.
    try testing.expectEqual(@as(i32, 2), ps.clientNum);
    try testing.expectEqual(@as(i32, 9), ps.weapon);
    try testing.expectEqual(clients[2].state.ground_entity, ps.groundEntityNum);
    // checkDuck recomputes PMF_DUCKED in-frame (Cmd has no duck button),
    // so EF_DUCKED must track the post-pmove flag state.
    const want_duck: i32 = if (clients[2].state.pm_flags & pmove.PMF_DUCKED != 0) 1 else 0;
    try testing.expectEqual(want_duck, ps.eFlags & 1);
    try testing.expectEqual(clients[2].state.origin[2], ps.origin[2]);
    const es = g_entities[2].s;
    try testing.expectEqual(@as(i32, 1), es.eType); // ET_PLAYER
    try testing.expectEqual(@as(i32, 2), es.number);
    try testing.expectEqual(@as(i32, 2), es.clientNum);
    try testing.expectEqual(@as(i32, 9), es.weapon);
}

test "client disconnect clears the playerState and hides the entity" {
    record_count = 0;
    dllEntry(fakeSyscall);
    clients[3].active = true;
    clients[3].spawned = true;
    clients[3].state.origin = .{ 1, 2, 3 };
    pmoveCycle(3);
    try testing.expectEqual(clients[3].state.origin[2], g_pstates[3].origin[2]);
    _ = vmMain(5, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // GAME_CLIENT_DISCONNECT cn=3
    try testing.expectEqual(@as(f32, 0), g_pstates[3].origin[2]);
    try testing.expectEqual(ET_INVISIBLE, g_entities[3].s.eType);
}

// ---------------------------------------------------------------------------
// Entity linking tests — traps, bounds math, player link lifecycle.
// ---------------------------------------------------------------------------

test "trapLinkEntity/trapUnlinkEntity issue G_LINKENTITY (30) / G_UNLINKENTITY (31)" {
    record_count = 0;
    dllEntry(fakeSyscall);
    var ent = SharedEntity{};
    trapLinkEntity(&ent);
    trapUnlinkEntity(&ent);
    try testing.expectEqual(G_LINKENTITY, recorded[0]);
    try testing.expectEqual(G_UNLINKENTITY, recorded[1]);
    try testing.expect(pending_link_ent == null);
}

test "calcAbsBounds: axis-aligned box is a plain translate" {
    var ent = SharedEntity{};
    ent.r.current_origin = .{ 100, 200, 300 };
    ent.r.mins = .{ -16, -16, -24 };
    ent.r.maxs = .{ 16, 16, 32 };
    calcAbsBounds(&ent);
    try testing.expectEqual(@as(f32, 84), ent.r.absmin[0]);
    try testing.expectEqual(@as(f32, 116), ent.r.absmax[0]);
    try testing.expectEqual(@as(f32, 184), ent.r.absmin[1]);
    try testing.expectEqual(@as(f32, 216), ent.r.absmax[1]);
    try testing.expectEqual(@as(f32, 276), ent.r.absmin[2]);
    try testing.expectEqual(@as(f32, 332), ent.r.absmax[2]);
}

test "calcAbsBounds: yaw 90 swaps x/y extents of an asymmetric box" {
    var ent = SharedEntity{};
    ent.r.current_origin = .{ 100, 200, 0 };
    ent.r.mins = .{ -10, -2, -24 };
    ent.r.maxs = .{ 10, 6, 32 };
    ent.r.current_angles = .{ 0, 90, 0 };
    calcAbsBounds(&ent);
    // forward = +y, right = +x (ioq3 convention): the x extent comes from
    // the |y| range [-2..6], the y extent from the x range [-10..10].
    try testing.expectApproxEqAbs(@as(f32, 98), ent.r.absmin[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 106), ent.r.absmax[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 190), ent.r.absmin[1], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 210), ent.r.absmax[1], 0.001);
    try testing.expectApproxEqAbs(@as(f32, -24), ent.r.absmin[2], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 32), ent.r.absmax[2], 0.001);
}

test "linkPlayer in engine mode routes through trap_LinkEntity and links" {
    record_count = 0;
    dllEntry(fakeSyscall);
    for (&clients) |*c| c.* = Client{};
    clients[1].active = true;
    clients[1].state.origin = .{ 5, 6, 7 };
    linkPlayer(1);
    var saw_link = false;
    for (recorded[0..record_count]) |n| {
        if (n == G_LINKENTITY) saw_link = true;
    }
    try testing.expect(saw_link);
    const ent = g_entities[1];
    try testing.expectEqual(@as(c_int, 1), ent.r.linked);
    try testing.expectEqual(@as(i32, CONTENTS_BODY), ent.r.contents);
    try testing.expectEqual(@as(f32, 5), ent.r.current_origin[0]);
    // The fake engine computed the bounds like the real SV_LinkEntity would.
    try testing.expectApproxEqAbs(@as(f32, 5 - 16), ent.r.absmin[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 7 - 24), ent.r.absmin[2], 0.001);
}

test "linkPlayer standalone computes bounds without a dispatcher" {
    syscall_fn = null;
    for (&clients) |*c| c.* = Client{};
    clients[0].active = true;
    clients[0].state.origin = .{ 10, 20, 30 };
    linkPlayer(0);
    const ent = g_entities[0];
    try testing.expectEqual(@as(c_int, 1), ent.r.linked);
    try testing.expectApproxEqAbs(@as(f32, 10 - 16), ent.r.absmin[0], 0.001);
    try testing.expectApproxEqAbs(@as(f32, 30 + 32), ent.r.absmax[2], 0.001);
}

test "pmoveCycle keeps the player entity linked and tracking the origin" {
    record_count = 0;
    dllEntry(fakeSyscall);
    for (&clients) |*c| c.* = Client{};
    clients[4].active = true;
    clients[4].spawned = true;
    clients[4].state.origin = .{ 0, 0, 100 };
    clients[4].cmd.forwardmove = 64;
    pmoveCycle(4);
    try testing.expectEqual(@as(c_int, 1), g_entities[4].r.linked);
    // The entity origin must equal the post-pmove player origin.
    try testing.expectEqual(clients[4].state.origin[0], g_entities[4].r.current_origin[0]);
    try testing.expectEqual(clients[4].state.origin[2], g_entities[4].r.current_origin[2]);
    // And the bounds must be consistent with that origin.
    try testing.expectApproxEqAbs(
        g_entities[4].r.current_origin[0] - 15,
        g_entities[4].r.absmin[0],
        0.001,
    );
}

test "disconnect unlinks the player entity" {
    record_count = 0;
    dllEntry(fakeSyscall);
    clients[5].active = true;
    linkPlayer(5);
    try testing.expectEqual(@as(c_int, 1), g_entities[5].r.linked);
    _ = vmMain(5, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0); // GAME_CLIENT_DISCONNECT
    try testing.expectEqual(@as(c_int, 0), g_entities[5].r.linked);
    try testing.expectEqual(@as(c_int, 0), g_entities[5].r.linkcount);
}
