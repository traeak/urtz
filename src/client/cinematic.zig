//! RoQ cinematics: Zig replacement for code/client/cl_cin.c.  Plays id's
//! RoQ videos: the "cinematic" command (the intro, full screen, taking the
//! client to CA_CINEMATIC), the UI's and cgame's CIN_* calls, and shaders
//! with a videoMap (CIN_UploadCinematic, from the renderer).  Each video
//! has a slot (a handle, 16 of them); they share one decoder state (cin),
//! as in the C, so a second video playing restarts the first.
//!
//! What the C reached in the client and renderer (cls.state, re.*,
//! glConfig, uivm) comes from code/client/client.h, translated by build.zig.
//!
//! The same as the C, which src/client/cinematic_test.zig compares against
//! (code/client/cl_cin.c with the bugs below fixed the same way), apart
//! from these.  In both:
//! - cin.file holds a whole chunk and the next chunk's header (the C read
//!   up to 65544 bytes into 65536), and past that, room for what a bad
//!   chunk makes the decoders read (a VQ chunk reads up to 70658 bytes for
//!   a 512x512 frame whatever its size), which stays zero.
//! - The first chunk's size is checked before it is read (RoQ_init didn't,
//!   so up to 16 MB went into cin.file).
//! - The chunks inside a PACKET must stay inside what was read (the C
//!   walked on through memory).
//! - The sound buffer holds a whole chunk's samples (the C's 32768 shorts
//!   overflowed for a mono chunk of more than 16384 bytes).
//! - QUAD_INFO's frame size must be 16 to 512 by 16 to 512, in whole
//!   16x16 blocks, or the video ends (the C took any size: past 512x512
//!   the frames overran cin.linbuf and qStatus, and 0 wrote through NULL).
//! - A VQ chunk before any QUAD_INFO is skipped (the C called a NULL
//!   function pointer, or wrote through a NULL quad).
//! - Motion compensation from outside cin.linbuf leaves the block as it
//!   is (the C read whatever was around it), and overlapping rows are
//!   copied as memmove would (the C used memcpy).
//! - roqF0/roqF1 are signed bytes (the C's char is unsigned on ARM).
//! - A slot is shut down (its file closed, the game state restored) once
//!   it is open, frame or no frame: the C needed a decoded frame first, so
//!   a video that ended, or was stopped, before its first frame kept its
//!   file and its slot (16 of them and CIN_HandleForVideo failed), and the
//!   intro left the client stuck in CA_CINEMATIC.  A file with a bad RoQ
//!   id is closed this way too, without touching the game state.
//! - A file of length 0 is closed (the C kept it open).
//! - A slot taken for a new video starts at FMV_IDLE: one run after it
//!   was closed can be left at FMV_EOF (it reopens "" and plays on to
//!   the end), and CIN_SetExtents and CIN_SetLooping refuse an EOF slot,
//!   so the new video kept the old one's extents and looping.
//! - CIN_RunCinematic returns the slot's status when it has just shut the
//!   video down (the C read cinTable[-1]), and the "cinematic" command's
//!   wait for the first frame stops then too (it read cinTable[-1]).
//! - That wait also stops when the video starts over: "cinematic x 2"
//!   (looping) of a file with no frame hung the client.
//! Not in the reference:
//! - Only the decoder paths the C could reach are here: 4 bytes a pixel,
//!   at normal size (the 1- and 2-byte, half and smoothed double paths of
//!   decodeCodeBook never ran: initRoQ always set 4, nothing set half or
//!   smootheddouble), and RllDecodeMonoToStereo/StereoToStereo (the C's
//!   other two Rll decoders had no callers).
//! - The 256x256 copy for old cards (glConfig.maxTextureSize <= 256) is a
//!   static buffer instead of hunk temp memory.
//! - A float that doesn't fit an int (a wild extent or clock) converts as
//!   x86-64 does (the C's conversion was undefined).
//! Still as the C: with com_timescale 0 the clock stands still, and
//! "cinematic" waits for a first frame forever.
const std = @import("std");
const builtin = @import("builtin");

const MAXSIZE = 8;
const MINSIZE = 4;
const DEFAULT_CIN_WIDTH = 512;
const DEFAULT_CIN_HEIGHT = 512;

const ROQ_QUAD = 0x1000;
const ROQ_QUAD_INFO = 0x1001;
const ROQ_CODEBOOK = 0x1002;
const ROQ_QUAD_VQ = 0x1011;
const ROQ_QUAD_JPEG = 0x1012;
const ROQ_QUAD_HANG = 0x1013;
const ROQ_PACKET = 0x1030;
const ZA_SOUND_MONO = 0x1020;
const ZA_SOUND_STEREO = 0x1021;

const MAX_VIDEO_HANDLES = 16;

const ROQ_CHUNK_MAX = 65536;
const ROQ_READ_MAX = ROQ_CHUNK_MAX + 8;
const ROQ_FILE_SIZE = ROQ_READ_MAX + 0x12000;

/// q_shared.h's MAX_OSPATH: PATH_MAX where limits.h has one.
const MAX_OSPATH = switch (builtin.os.tag) {
    .linux => 4096,
    .windows => 260,
    .macos, .ios, .freebsd, .netbsd, .openbsd, .dragonfly => 1024,
    else => 256,
};

// e_status
const FMV_IDLE = 0;
const FMV_PLAY = 1;
const FMV_EOF = 2;
const FMV_LOOPED = 5;

const CIN_system = 1;
const CIN_loop = 2;
const CIN_hold = 4;
const CIN_silent = 8;
const CIN_shader = 16;

const CA_DISCONNECTED = 1;
const CA_CINEMATIC = 9;
const EXEC_APPEND = 2;
const ERR_DROP = 1;
const SCREEN_WIDTH = 640;
const SCREEN_HEIGHT = 480;

/// The head of q_shared.h's cvar_t, as far as integer.
const Cvar = extern struct {
    name: ?[*:0]u8,
    string: ?[*:0]u8,
    resetString: ?[*:0]u8,
    latchedString: ?[*:0]u8,
    flags: c_int,
    modified: c_int,
    modificationCount: c_int,
    value: f32,
    integer: c_int,
};

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_sprintf(dest: [*]u8, size: c_int, fmt: [*:0]const u8, ...) c_int;
extern fn va(fmt: [*:0]const u8, ...) [*:0]u8;
extern fn Q_stricmp(a: [*:0]const u8, b: [*:0]const u8) c_int;
extern fn FS_FOpenFileRead(name: [*:0]const u8, file: *c_int, uniqueFile: c_int) c_int;
extern fn FS_FCloseFile(f: c_int) void;
extern fn FS_Read(buffer: *anyopaque, len: c_int, f: c_int) c_int;
extern fn Sys_BeginStreamedFile(f: c_int, readahead: c_int) void;
extern fn Sys_EndStreamedFile(f: c_int) void;
extern fn Sys_StreamedRead(buffer: *anyopaque, size: c_int, count: c_int, f: c_int) c_int;
extern fn CL_ScaledMilliseconds() c_int;
extern fn S_RawSamples(samples: c_int, rate: c_int, width: c_int, channels: c_int, data: [*]const u8, volume: f32) void;
extern fn S_Update() void;
extern fn S_StopAllSounds() void;
extern fn Cvar_VariableString(name: [*:0]const u8) [*:0]u8;
extern fn Cvar_Set(name: [*:0]const u8, value: [*:0]const u8) void;
extern fn Cbuf_ExecuteText(exec_when: c_int, text: [*:0]const u8) void;
extern fn Con_Close() void;
extern fn SCR_AdjustFrom640(x: *f32, y: *f32, w: *f32, h: *f32) void;
extern fn Cmd_Argv(i: c_int) [*:0]u8;

// The client's and the renderer's state (code/client/client.h, translated)
const client = @import("client_c");

fn clsState() c_int {
    return @intCast(client.cls.state);
}

fn setClsState(state: c_int) void {
    client.cls.state = @intCast(state);
}

/// rage pro is very slow at 512 wide textures, voodoo can't do it at all
fn hwLimited() bool {
    return client.glConfig.hardwareType == client.GLHW_RAGEPRO or client.glConfig.maxTextureSize <= 256;
}

fn closeMenu() void {
    if (client.uivm != null) _ = client.VM_Call(client.uivm, client.UI_SET_ACTIVE_MENU, client.UIMENU_NONE);
}

fn drawStretchRaw(x: c_int, y: c_int, w: c_int, h: c_int, cols: c_int, rows: c_int, data: [*]const u8, handle: c_int, dirty: c_int) void {
    client.re.DrawStretchRaw.?(x, y, w, h, cols, rows, data, handle, @intCast(dirty));
}

fn uploadCinematic(w: c_int, h: c_int, cols: c_int, rows: c_int, data: [*]const u8, handle: c_int, dirty: c_int) void {
    client.re.UploadCinematic.?(w, h, cols, rows, data, handle, @intCast(dirty));
}

extern var com_timescale: *Cvar;
extern var cl_inGameVideo: *Cvar;
extern var s_rawend: c_int;
extern var s_soundtime: c_int;

// ---- float conversions as x86-64 does them ---------------------------------

fn toInt(f: f32) c_int {
    if (-2147483648.0 <= f and f < 2147483648.0) return @intFromFloat(f);
    return std.math.minInt(c_int);
}

fn toI64(f: f32) i64 {
    if (-9223372036854775808.0 <= f and f < 9223372036854775808.0) return @intFromFloat(f);
    return std.math.minInt(i64);
}

/// float to unsigned int: through a 64-bit integer, as clang does.
fn toU32(f: f32) u32 {
    return @truncate(@as(u64, @bitCast(toI64(f))));
}

/// CL_ScaledMilliseconds()*com_timescale->value, as the C (an int times
/// a float).
fn scaledNow() f32 {
    return @as(f32, @floatFromInt(CL_ScaledMilliseconds())) * com_timescale.value;
}

// ---- state -----------------------------------------------------------------

var ROQ_YY_tab: [256]i32 = @splat(0);
var ROQ_UB_tab: [256]i32 = @splat(0);
var ROQ_UG_tab: [256]i32 = @splat(0);
var ROQ_VG_tab: [256]i32 = @splat(0);
var ROQ_VR_tab: [256]i32 = @splat(0);
// the C's unsigned short vq2[256*16*4], vq4[256*64*4] and vq8[256*256*4],
// which it used as unsigned ints at 4 bytes a pixel
var vq2: [256 * 16 * 2]u32 = @splat(0);
var vq4: [256 * 64 * 2]u32 = @splat(0);
var vq8: [256 * 256 * 2]u32 = @splat(0);

/// A quad: an offset in cin.linbuf, plus one, so that 0 (the C's NULL,
/// and what a memset leaves) ends the list.
const Quad = u32;

/// cinematics_t
const Cin = struct {
    linbuf: [DEFAULT_CIN_WIDTH * DEFAULT_CIN_HEIGHT * 4 * 2]u8 = @splat(0),
    file: [ROQ_FILE_SIZE]u8 = @splat(0),
    sqrTable: [256]i16 = @splat(0),
    mcomp: [256]c_int = @splat(0),
    qStatus: [2][32768]Quad = @splat(@splat(0)),
    oldXOff: i64 = 0,
    oldYOff: i64 = 0,
    oldysize: i64 = 0,
    oldxsize: i64 = 0,
    currentHandle: c_int = 0,
};

/// Back to the state at load, for src/client/cinematic_test.zig.
pub fn testReset() void {
    @memset(std.mem.asBytes(&cin), 0);
    cinTable = @splat(.{});
    currentHandle = -1;
    CL_handle = -1;
    roqRestarts = 0;
    @memset(&vq2, 0);
    @memset(&vq4, 0);
    @memset(&vq8, 0);
}

/// cin_cache
const Slot = struct {
    fileName: [MAX_OSPATH]u8 = @splat(0),
    CIN_WIDTH: c_int = 0,
    CIN_HEIGHT: c_int = 0,
    xpos: c_int = 0,
    ypos: c_int = 0,
    width: c_int = 0,
    height: c_int = 0,
    looping: bool = false,
    holdAtEnd: bool = false,
    dirty: bool = false,
    alterGameState: bool = false,
    silent: bool = false,
    shader: bool = false,
    iFile: c_int = 0,
    status: c_int = FMV_IDLE,
    startTime: u32 = 0,
    lastTime: u32 = 0,
    tfps: i64 = 0,
    RoQPlayed: i64 = 0,
    ROQSize: i64 = 0,
    RoQFrameSize: u32 = 0,
    onQuad: i64 = 0,
    numQuads: i64 = 0,
    samplesPerLine: i64 = 0,
    roq_id: u32 = 0,
    screenDelta: i64 = 0,
    /// a QUAD_INFO has been read (the C's VQ0/VQ1 were set)
    vqReady: bool = false,
    samplesPerPixel: i64 = 0,
    xsize: u32 = 0,
    ysize: u32 = 0,
    maxsize: u32 = 0,
    minsize: u32 = 0,
    inMemory: c_int = 0,
    normalBuffer0: i64 = 0,
    roq_flags: i64 = 0,
    roqF0: i64 = 0,
    roqF1: i64 = 0,
    t: [2]i64 = .{ 0, 0 },
    roqFPS: i64 = 0,
    playonwalls: c_int = 0,
    /// the frame to show: an offset in cin.linbuf plus one, 0 for none
    buf: u32 = 0,
    drawX: i64 = 0,
    drawY: i64 = 0,

    fn open(self: *const Slot) bool {
        return self.fileName[0] != 0;
    }
    fn name(self: *const Slot) [*:0]const u8 {
        return @ptrCast(&self.fileName);
    }
};

var cin: Cin = .{};
var cinTable: [MAX_VIDEO_HANDLES]Slot = @splat(.{});
var currentHandle: c_int = -1;
var CL_handle: c_int = -1;
/// roqReset calls, for CL_PlayCinematic_f
var roqRestarts: c_int = 0;

fn cur() *Slot {
    return &cinTable[@intCast(currentHandle)];
}

fn validHandle(handle: c_int) bool {
    return 0 <= handle and handle < MAX_VIDEO_HANDLES;
}

fn bufPtr(c: *const Slot) [*]u8 {
    return cin.linbuf[c.buf - 1 ..].ptr;
}

// ---- the public calls ------------------------------------------------------

pub export fn CIN_CloseAllVideos() void {
    for (0..MAX_VIDEO_HANDLES) |i| {
        if (cinTable[i].open()) _ = CIN_StopCinematic(@intCast(i));
    }
}

fn handleForVideo() c_int {
    for (0..MAX_VIDEO_HANDLES) |i| {
        if (!cinTable[i].open()) return @intCast(i);
    }
    Com_Error(ERR_DROP, "CIN_HandleForVideo: none free");
}

fn rllSetupTable() void {
    for (0..128) |z| {
        cin.sqrTable[z] = @intCast(z * z);
        cin.sqrTable[z + 128] = -cin.sqrTable[z];
    }
}

/// A mono chunk (size bytes at from) to size stereo samples.
fn rllDecodeMonoToStereo(from: []const u8, to: []i16, size: u32, flag: u16) c_int {
    var prev: i32 = flag;
    for (0..size) |z| {
        prev = @as(i16, @truncate(prev + cin.sqrTable[from[z]]));
        to[z * 2 + 0] = @intCast(prev);
        to[z * 2 + 1] = @intCast(prev);
    }
    return @intCast(size);
}

/// A stereo chunk (size bytes at from, rounded up to a pair) to size/2
/// stereo samples.
fn rllDecodeStereoToStereo(from: []const u8, to: []i16, size: u32, flag: u16) c_int {
    var prevL: i32 = flag & 0xff00;
    var prevR: i32 = @as(i32, flag & 0x00ff) << 8;
    var z: usize = 0;
    var zz: usize = 0;
    while (z < size) : (z += 2) {
        prevL = @as(i16, @truncate(prevL + cin.sqrTable[from[zz]]));
        prevR = @as(i16, @truncate(prevR + cin.sqrTable[from[zz + 1]]));
        zz += 2;
        to[z + 0] = @intCast(prevL);
        to[z + 1] = @intCast(prevR);
    }
    return @intCast(size >> 1);
}

// ---- the VQ decoder --------------------------------------------------------

fn vqBytes(which: []u32) []u8 {
    return std.mem.sliceAsBytes(which);
}

/// size rows of size*4 bytes from src to dst, spl apart: row by row, as
/// memmove would.
fn move(src: usize, dst: usize, spl: usize, comptime size: usize) void {
    for (0..size) |i| {
        @memmove(cin.linbuf[dst + i * spl ..][0 .. size * 4], cin.linbuf[src + i * spl ..][0 .. size * 4]);
    }
}

/// size rows of size*4 bytes from a codebook entry to dst.
fn blit(src: []const u8, dst: usize, spl: usize, comptime size: usize) void {
    for (0..size) |i| {
        @memcpy(cin.linbuf[dst + i * spl ..][0 .. size * 4], src[i * size * 4 ..][0 .. size * 4]);
    }
}

/// The offset in cin.linbuf of the motion compensated source of a block
/// at dst, null when it isn't all there.
fn mcompSource(dst: usize, mc: c_int, spl: usize, comptime size: usize) ?usize {
    const off: i64 = @as(i64, @intCast(dst)) + mc;
    if (off < 0 or cin.linbuf.len < off + @as(i64, @intCast((size - 1) * spl + size * 4))) return null;
    return @intCast(off);
}

/// blitVQQuad32fs: a VQ chunk's data, at cin.file[at..], onto the quads.
fn blitVQQuad32fs(status: []const Quad, at: usize) void {
    var newd: u16 = 0;
    var celdata: u16 = 0;
    var index: usize = 0;
    var d = at;
    const data = &cin.file;
    const spl: usize = @intCast(cur().samplesPerLine);
    const v2 = vqBytes(&vq2);
    const v4 = vqBytes(&vq4);
    const v8 = vqBytes(&vq8);

    while (true) {
        if (newd == 0) {
            newd = 7;
            celdata = @as(u16, data[d]) +% @as(u16, data[d + 1]) *% 256;
            d += 2;
        } else newd -= 1;

        var code: u16 = celdata & 0xc000;
        celdata <<= 2;
        const q = status[index] -% 1; // (unused for a skipped block)

        switch (code) {
            0x8000 => { // vq code
                blit(v8[@as(usize, data[d]) * 256 ..], q, spl, 8);
                d += 1;
                index += 5;
            },
            0xc000 => { // drop
                index += 1; // skip 8x8
                for (0..4) |_| {
                    if (newd == 0) {
                        newd = 7;
                        celdata = @as(u16, data[d]) +% @as(u16, data[d + 1]) *% 256;
                        d += 2;
                    } else newd -= 1;

                    code = celdata & 0xc000;
                    celdata <<= 2;
                    const s = status[index] -% 1;

                    switch (code) { // code in top two bits of code
                        0x8000 => { // 4x4 vq code
                            blit(v4[@as(usize, data[d]) * 64 ..], s, spl, 4);
                            d += 1;
                        },
                        0xc000 => { // 2x2 vq code
                            blit(v2[@as(usize, data[d]) * 16 ..], s, spl, 2);
                            blit(v2[@as(usize, data[d + 1]) * 16 ..], s + 8, spl, 2);
                            blit(v2[@as(usize, data[d + 2]) * 16 ..], s + spl * 2, spl, 2);
                            blit(v2[@as(usize, data[d + 3]) * 16 ..], s + spl * 2 + 8, spl, 2);
                            d += 4;
                        },
                        0x4000 => { // motion compensation
                            if (mcompSource(s, cin.mcomp[data[d]], spl, 4)) |src| move(src, s, spl, 4);
                            d += 1;
                        },
                        else => {},
                    }
                    index += 1;
                }
            },
            0x4000 => { // motion compensation
                if (mcompSource(q, cin.mcomp[data[d]], spl, 8)) |src| move(src, q, spl, 8);
                d += 1;
                index += 5;
            },
            else => index += 5,
        }
        if (status[index] == 0) break;
    }
}

fn genYUVTables() void {
    const t_ub: f32 = (1.77200 / 2.0) * @as(f32, 1 << 6) + 0.5;
    const t_vr: f32 = (1.40200 / 2.0) * @as(f32, 1 << 6) + 0.5;
    const t_ug: f32 = (0.34414 / 2.0) * @as(f32, 1 << 6) + 0.5;
    const t_vg: f32 = (0.71414 / 2.0) * @as(f32, 1 << 6) + 0.5;
    for (0..256) |i| {
        const x: f32 = @floatFromInt(2 * @as(i32, @intCast(i)) - 255);
        ROQ_UB_tab[i] = @intFromFloat((t_ub * x) + (1 << 5));
        ROQ_VR_tab[i] = @intFromFloat((t_vr * x) + (1 << 5));
        ROQ_UG_tab[i] = @intFromFloat(-t_ug * x);
        ROQ_VG_tab[i] = @intFromFloat((-t_vg * x) + (1 << 5));
        ROQ_YY_tab[i] = @intCast((i << 6) | (i >> 2));
    }
}

fn yuvToRgb24(y: u8, u: u8, v: u8) u32 {
    const YY = ROQ_YY_tab[y];
    const r = std.math.clamp((YY + ROQ_VR_tab[v]) >> 6, 0, 255);
    const g = std.math.clamp((YY + ROQ_UG_tab[u] + ROQ_VG_tab[v]) >> 6, 0, 255);
    const b = std.math.clamp((YY + ROQ_UB_tab[u]) >> 6, 0, 255);
    const rgba: u32 = @as(u32, @intCast(r)) | @as(u32, @intCast(g)) << 8 | @as(u32, @intCast(b)) << 16 | 255 << 24;
    return std.mem.nativeToLittle(u32, rgba);
}

/// VQ2TO4: four 2x2 entries (a pair from a and b, twice) into a 4x4 (c)
/// and an 8x8 (d, each pixel doubled).
fn vq2to4(a: *usize, b: *usize, c: *usize, d: *usize) void {
    const A = [2]u32{ vq2[a.*], vq2[a.* + 1] };
    const B = [2]u32{ vq2[b.*], vq2[b.* + 1] };
    const cs = [4]u32{ A[0], A[1], B[0], B[1] };
    const ds = [16]u32{ A[0], A[0], A[1], A[1], B[0], B[0], B[1], B[1], A[0], A[0], A[1], A[1], B[0], B[0], B[1], B[1] };
    @memcpy(vq4[c.*..][0..4], &cs);
    @memcpy(vq8[d.*..][0..16], &ds);
    c.* += 4;
    d.* += 16;
    a.* += 2;
    b.* += 2;
}

/// decodeCodeBook at 4 bytes a pixel, normal size: a codebook chunk at
/// cin.file[at..].
fn decodeCodeBook(at: usize, roq_flags: u16) void {
    var two: usize = 256;
    var four: usize = 256;
    if (roq_flags != 0) {
        two = roq_flags >> 8;
        if (two == 0) two = 256;
        four = roq_flags & 0xff;
    }
    four *= 2;

    const input = &cin.file;
    var in = at;
    for (0..two) |i| {
        const y0 = input[in];
        const y1 = input[in + 1];
        const y2 = input[in + 2];
        const y3 = input[in + 3];
        const cr = input[in + 4];
        const cb = input[in + 5];
        in += 6;
        vq2[i * 4 + 0] = yuvToRgb24(y0, cr, cb);
        vq2[i * 4 + 1] = yuvToRgb24(y1, cr, cb);
        vq2[i * 4 + 2] = yuvToRgb24(y2, cr, cb);
        vq2[i * 4 + 3] = yuvToRgb24(y3, cr, cb);
    }

    var c: usize = 0;
    var d: usize = 0;
    for (0..four) |_| {
        var a: usize = @as(usize, input[in]) * 4;
        var b: usize = @as(usize, input[in + 1]) * 4;
        in += 2;
        for (0..2) |_| vq2to4(&a, &b, &c, &d);
    }
}

fn recurseQuad(startX: i64, startY: i64, quadSize_: i64, xOff: i64, yOff: i64) void {
    var quadSize = quadSize_;
    const c = cur();
    const offset = c.screenDelta;
    const lowx: i64 = 0;
    const lowy: i64 = 0;
    var bigx: i64 = c.xsize;
    var bigy: i64 = c.ysize;
    if (c.CIN_WIDTH < bigx) bigx = c.CIN_WIDTH;
    if (c.CIN_HEIGHT < bigy) bigy = c.CIN_HEIGHT;

    if (lowx <= startX and startX + quadSize <= bigx and startY + quadSize <= bigy and lowy <= startY and quadSize <= MAXSIZE) {
        const useY = startY;
        const scroff = (useY + ((c.CIN_HEIGHT - bigy) >> 1) + yOff) * c.samplesPerLine + (startX + xOff) * c.samplesPerPixel;
        const n: usize = @intCast(c.onQuad);
        cin.qStatus[0][n] = @intCast(scroff + 1);
        cin.qStatus[1][n] = @intCast(scroff + offset + 1);
        c.onQuad += 1;
    }

    if (quadSize != MINSIZE) {
        quadSize >>= 1;
        recurseQuad(startX, startY, quadSize, xOff, yOff);
        recurseQuad(startX + quadSize, startY, quadSize, xOff, yOff);
        recurseQuad(startX, startY + quadSize, quadSize, xOff, yOff);
        recurseQuad(startX + quadSize, startY + quadSize, quadSize, xOff, yOff);
    }
}

fn setupQuad(xOff: i64, yOff: i64) void {
    const c = cur();
    if (xOff == cin.oldXOff and yOff == cin.oldYOff and c.ysize == cin.oldysize and c.xsize == cin.oldxsize) return;

    cin.oldXOff = xOff;
    cin.oldYOff = yOff;
    cin.oldysize = c.ysize;
    cin.oldxsize = c.xsize;

    var numQuadCels: i64 = (c.xsize * c.ysize) / 16;
    numQuadCels += @divTrunc(numQuadCels, 4);
    numQuadCels += 64; // for overflow

    c.onQuad = 0;

    var y: i64 = 0;
    while (y < c.ysize) : (y += 16) {
        var x: i64 = 0;
        while (x < c.xsize) : (x += 16) recurseQuad(x, y, 16, xOff, yOff);
    }

    var i: usize = @intCast(numQuadCels - 64);
    while (i < numQuadCels) : (i += 1) {
        cin.qStatus[0][i] = 0; // eoq
        cin.qStatus[1][i] = 0; // eoq
    }
}

fn readQuadInfo(q: []const u8) bool {
    if (currentHandle < 0) return false;
    const c = cur();

    const xsize = @as(u32, q[0]) + @as(u32, q[1]) * 256;
    const ysize = @as(u32, q[2]) + @as(u32, q[3]) * 256;
    if (xsize == 0 or ysize == 0 or DEFAULT_CIN_WIDTH < xsize or DEFAULT_CIN_HEIGHT < ysize or xsize & 15 != 0 or ysize & 15 != 0) {
        Com_DPrintf("readQuadInfo: bad size %ix%i\n", xsize, ysize);
        c.status = FMV_EOF;
        return false;
    }

    c.xsize = xsize;
    c.ysize = ysize;
    c.maxsize = @as(u32, q[4]) + @as(u32, q[5]) * 256;
    c.minsize = @as(u32, q[6]) + @as(u32, q[7]) * 256;

    c.CIN_HEIGHT = @intCast(c.ysize);
    c.CIN_WIDTH = @intCast(c.xsize);

    c.samplesPerLine = c.CIN_WIDTH * c.samplesPerPixel;
    c.screenDelta = c.CIN_HEIGHT * c.samplesPerLine;

    c.vqReady = true;

    c.t[0] = c.screenDelta;
    c.t[1] = -c.screenDelta;

    c.drawX = c.CIN_WIDTH;
    c.drawY = c.CIN_HEIGHT;

    // rage pro is very slow at 512 wide textures, voodoo can't do it at all
    if (hwLimited()) {
        if (256 < c.drawX) c.drawX = 256;
        if (256 < c.drawY) c.drawY = 256;
        if (c.CIN_WIDTH != 256 or c.CIN_HEIGHT != 256) {
            Com_Printf("HACK: approxmimating cinematic for Rage Pro or Voodoo\n");
        }
    }
    return true;
}

fn roqPrepMcomp(xoff: i64, yoff: i64) void {
    const c = cur();
    var i = c.samplesPerLine;
    var j = c.samplesPerPixel;
    if (c.xsize == c.ysize *% 4) {
        j = j + j;
        i = i + i;
    }
    for (0..16) |y| {
        const temp2 = (@as(i64, @intCast(y)) + yoff - 8) * i;
        for (0..16) |x| {
            const temp = (@as(i64, @intCast(x)) + xoff - 8) * j;
            cin.mcomp[(x * 16) + y] = @intCast(c.normalBuffer0 - (temp2 + temp));
        }
    }
}

fn initRoQ() void {
    if (currentHandle < 0) return;
    cur().samplesPerPixel = 4;
    genYUVTables();
    rllSetupTable();
}

fn roqReset() void {
    if (currentHandle < 0) return;
    const c = cur();
    Sys_EndStreamedFile(c.iFile);
    FS_FCloseFile(c.iFile);
    _ = FS_FOpenFileRead(c.name(), &c.iFile, 1);
    // let the background thread start reading ahead
    Sys_BeginStreamedFile(c.iFile, 0x10000);
    _ = Sys_StreamedRead(&cin.file, 16, 1, c.iFile);
    roqInit();
    c.status = FMV_LOOPED;
    roqRestarts +%= 1;
}

/// At the end of the file: loop, stop or hold.
fn atEnd(c: *Slot) void {
    if (!c.holdAtEnd) {
        if (c.looping) roqReset() else c.status = FMV_EOF;
    } else c.status = FMV_IDLE;
}

var sbuf: [ROQ_CHUNK_MAX * 2 + 2]i16 = @splat(0); // a mono chunk, made stereo

fn roqInterrupt() void {
    if (currentHandle < 0) return;
    const c = cur();

    // RoQ_init doesn't check the first chunk's size
    if (ROQ_CHUNK_MAX < c.RoQFrameSize) {
        c.status = FMV_EOF;
        return;
    }
    _ = Sys_StreamedRead(&cin.file, @intCast(c.RoQFrameSize + 8), 1, c.iFile);
    if (c.ROQSize <= c.RoQPlayed) {
        atEnd(c);
        return;
    }

    var fd: usize = 0; // framedata, in cin.file
    while (true) {
        // new frame is ready
        switch (c.roq_id) {
            ROQ_QUAD_VQ => vq: {
                // not before a QUAD_INFO has laid out the quads
                if (!c.vqReady or cin.qStatus[0][0] == 0) break :vq;
                c.normalBuffer0 = c.t[@intCast(c.numQuads & 1)];
                roqPrepMcomp(c.roqF0, c.roqF1);
                if (c.numQuads & 1 != 0) {
                    blitVQQuad32fs(&cin.qStatus[1], fd);
                    c.buf = @intCast(c.screenDelta + 1);
                } else {
                    blitVQQuad32fs(&cin.qStatus[0], fd);
                    c.buf = 1;
                }
                if (c.numQuads == 0) { // first frame
                    const n: usize = @intCast(c.samplesPerLine * c.ysize);
                    const sd: usize = @intCast(c.screenDelta);
                    @memcpy(cin.linbuf[sd..][0..n], cin.linbuf[0..n]);
                }
                c.numQuads += 1;
                c.dirty = true;
            },
            ROQ_CODEBOOK => decodeCodeBook(fd, @truncate(@as(u64, @bitCast(c.roq_flags)))),
            ZA_SOUND_MONO => if (!c.silent) {
                const ssize = rllDecodeMonoToStereo(cin.file[fd..], &sbuf, c.RoQFrameSize, @truncate(@as(u64, @bitCast(c.roq_flags))));
                S_RawSamples(ssize, 22050, 2, 1, std.mem.sliceAsBytes(&sbuf).ptr, 1.0);
            },
            ZA_SOUND_STEREO => if (!c.silent) {
                if (c.numQuads == -1) {
                    S_Update();
                    s_rawend = s_soundtime;
                }
                const ssize = rllDecodeStereoToStereo(cin.file[fd..], &sbuf, c.RoQFrameSize, @truncate(@as(u64, @bitCast(c.roq_flags))));
                S_RawSamples(ssize, 22050, 2, 2, std.mem.sliceAsBytes(&sbuf).ptr, 1.0);
            },
            ROQ_QUAD_INFO => {
                if (c.numQuads == -1 and readQuadInfo(cin.file[fd..])) {
                    setupQuad(0, 0);
                    // we need to use CL_ScaledMilliseconds because of the smp mode calls from the renderer
                    c.startTime = toU32(scaledNow());
                    c.lastTime = c.startTime;
                }
                if (c.numQuads != 1) c.numQuads = 0;
            },
            ROQ_PACKET => {
                c.inMemory = @intCast(c.roq_flags);
                c.RoQFrameSize = 0; // for header
            },
            ROQ_QUAD_HANG => c.RoQFrameSize = 0,
            ROQ_QUAD_JPEG => {},
            else => c.status = FMV_EOF,
        }

        // read in next frame data
        if (c.ROQSize <= c.RoQPlayed) {
            atEnd(c);
            return;
        }
        // (a PACKET's chunks must stay inside what was read)
        if (ROQ_READ_MAX < fd + c.RoQFrameSize + 8) {
            c.status = FMV_EOF;
            return;
        }
        fd += c.RoQFrameSize;
        const h = cin.file[fd..][0..8];
        c.roq_id = @as(u32, h[0]) + @as(u32, h[1]) * 256;
        c.RoQFrameSize = @as(u32, h[2]) + @as(u32, h[3]) * 256 + @as(u32, h[4]) * 65536;
        c.roq_flags = @as(i64, h[6]) + @as(i64, h[7]) * 256;
        c.roqF0 = @as(i8, @bitCast(h[7]));
        c.roqF1 = @as(i8, @bitCast(h[6]));

        if (65536 < c.RoQFrameSize or c.roq_id == 0x1084) {
            Com_DPrintf("roq_size>65536||roq_id==0x1084\n");
            c.status = FMV_EOF;
            if (c.looping) roqReset();
            return;
        }
        if (c.inMemory != 0 and c.status != FMV_EOF) {
            c.inMemory -= 1;
            fd += 8;
            if (ROQ_READ_MAX < fd + c.RoQFrameSize) {
                c.status = FMV_EOF;
                return;
            }
            continue;
        }
        break;
    }
    // one more frame hits the dust
    c.RoQPlayed += c.RoQFrameSize + 8;
}

fn roqInit() void {
    const c = cur();
    // we need to use CL_ScaledMilliseconds because of the smp mode calls from the renderer
    c.startTime = toU32(scaledNow());
    c.lastTime = c.startTime;

    c.RoQPlayed = 24;

    // get frame rate
    c.roqFPS = @as(i64, cin.file[6]) + @as(i64, cin.file[7]) * 256;
    if (c.roqFPS == 0) c.roqFPS = 30;

    c.numQuads = -1;

    c.roq_id = @as(u32, cin.file[8]) + @as(u32, cin.file[9]) * 256;
    c.RoQFrameSize = @as(u32, cin.file[10]) + @as(u32, cin.file[11]) * 256 + @as(u32, cin.file[12]) * 65536;
    c.roq_flags = @as(i64, cin.file[14]) + @as(i64, cin.file[15]) * 256;
}

fn roqShutdown() void {
    const c = cur();
    // (a slot that is open, whether or not it has a frame yet)
    if (!c.open()) return;
    if (c.status == FMV_IDLE) return;
    Com_DPrintf("finished cinematic\n");
    c.status = FMV_IDLE;

    if (c.iFile != 0) {
        Sys_EndStreamedFile(c.iFile);
        FS_FCloseFile(c.iFile);
        c.iFile = 0;
    }

    if (c.alterGameState) {
        setClsState(CA_DISCONNECTED);
        // we can't just do a vstr nextmap, because
        // if we are aborting the intro cinematic with
        // a devmap command, nextmap would be valid by
        // the time it was referenced
        const s = Cvar_VariableString("nextmap");
        if (s[0] != 0) {
            Cbuf_ExecuteText(EXEC_APPEND, va("%s\n", s));
            Cvar_Set("nextmap", "");
        }
        CL_handle = -1;
    }
    c.fileName[0] = 0;
    currentHandle = -1;
}

pub export fn CIN_StopCinematic(handle: c_int) c_int {
    if (!validHandle(handle) or cinTable[@intCast(handle)].status == FMV_EOF) return FMV_EOF;
    currentHandle = handle;
    const c = cur();

    Com_DPrintf("trFMV::stop(), closing %s\n", c.name());

    if (!c.open()) return FMV_EOF;

    if (c.alterGameState) {
        if (clsState() != CA_CINEMATIC) return c.status;
    }
    c.status = FMV_EOF;
    roqShutdown();

    return FMV_EOF;
}

/// Fetch and decompress the pending frame.
pub export fn CIN_RunCinematic(handle: c_int) c_int {
    if (!validHandle(handle) or cinTable[@intCast(handle)].status == FMV_EOF) return FMV_EOF;
    const slot = &cinTable[@intCast(handle)];

    if (cin.currentHandle != handle) {
        currentHandle = handle;
        cin.currentHandle = currentHandle;
        slot.status = FMV_EOF;
        roqReset();
    }

    if (slot.playonwalls < -1) return slot.status;

    currentHandle = handle;
    const c = slot;

    if (c.alterGameState) {
        if (clsState() != CA_CINEMATIC) return c.status;
    }

    if (c.status == FMV_IDLE) return c.status;

    // we need to use CL_ScaledMilliseconds because of the smp mode calls from the renderer
    const thisTime = toInt(scaledNow());
    if (c.shader) {
        const delta: i32 = @bitCast(@as(u32, @bitCast(thisTime)) -% c.lastTime);
        if (delta != std.math.minInt(i32) and 100 < @abs(delta)) {
            c.startTime +%= @as(u32, @bitCast(thisTime)) -% c.lastTime;
        }
    }
    // we need to use CL_ScaledMilliseconds because of the smp mode calls from the renderer
    c.tfps = toI64(((scaledNow() - @as(f32, @floatFromInt(c.startTime))) * 3) / 100);

    var start: c_int = @bitCast(c.startTime);
    while (c.tfps != c.numQuads and c.status == FMV_PLAY) {
        roqInterrupt();
        if (@as(u32, @bitCast(start)) != c.startTime) {
            // we need to use CL_ScaledMilliseconds because of the smp mode calls from the renderer
            c.tfps = toI64(((scaledNow() - @as(f32, @floatFromInt(c.startTime))) * 3) / 100);
            start = @bitCast(c.startTime);
        }
    }

    c.lastTime = @bitCast(thisTime);

    if (c.status == FMV_LOOPED) c.status = FMV_PLAY;

    if (c.status == FMV_EOF) {
        if (c.looping) roqReset() else roqShutdown();
    }

    return c.status;
}

pub export fn CIN_PlayCinematic(arg: [*:0]const u8, x: c_int, y: c_int, w: c_int, h: c_int, systemBits: c_int) c_int {
    var name: [MAX_OSPATH]u8 = undefined;
    const a = std.mem.span(arg);

    if (std.mem.indexOfScalar(u8, a, '/') == null and std.mem.indexOfScalar(u8, a, '\\') == null) {
        _ = Com_sprintf(&name, name.len, "video/%s", arg);
    } else {
        _ = Com_sprintf(&name, name.len, "%s", arg);
    }
    const nm = std.mem.sliceTo(&name, 0);

    if (systemBits & CIN_system == 0) {
        for (0..MAX_VIDEO_HANDLES) |i| {
            if (std.mem.eql(u8, std.mem.sliceTo(&cinTable[i].fileName, 0), nm)) return @intCast(i);
        }
    }

    Com_DPrintf("SCR_PlayCinematic( %s )\n", arg);

    @memset(std.mem.asBytes(&cin), 0);
    currentHandle = handleForVideo();
    const c = cur();

    cin.currentHandle = currentHandle;

    @memcpy(c.fileName[0 .. nm.len + 1], name[0 .. nm.len + 1]);
    // (a slot run after it closed can be left at FMV_EOF, which
    // CIN_SetExtents and CIN_SetLooping refuse)
    c.status = FMV_IDLE;

    c.ROQSize = 0;
    c.ROQSize = FS_FOpenFileRead(c.name(), &c.iFile, 1);

    if (c.ROQSize <= 0) {
        Com_DPrintf("play(%s), ROQSize<=0\n", arg);
        // (a file of length 0 is open)
        if (c.iFile != 0) {
            FS_FCloseFile(c.iFile);
            c.iFile = 0;
        }
        c.fileName[0] = 0;
        return -1;
    }

    CIN_SetExtents(currentHandle, x, y, w, h);
    CIN_SetLooping(currentHandle, @intFromBool(systemBits & CIN_loop != 0));

    c.CIN_HEIGHT = DEFAULT_CIN_HEIGHT;
    c.CIN_WIDTH = DEFAULT_CIN_WIDTH;
    c.holdAtEnd = systemBits & CIN_hold != 0;
    c.alterGameState = systemBits & CIN_system != 0;
    c.playonwalls = 1;
    c.silent = systemBits & CIN_silent != 0;
    c.shader = systemBits & CIN_shader != 0;

    if (c.alterGameState) {
        // close the menu
        closeMenu();
    } else {
        c.playonwalls = cl_inGameVideo.integer;
    }

    initRoQ();

    _ = FS_Read(&cin.file, 16, c.iFile);

    const RoQID = @as(u16, cin.file[0]) + @as(u16, cin.file[1]) * 256;
    if (RoQID == 0x1084) {
        roqInit();
        // let the background thread start reading ahead
        Sys_BeginStreamedFile(c.iFile, 0x10000);

        c.status = FMV_PLAY;
        Com_DPrintf("trFMV::play(), playing %s\n", arg);

        if (c.alterGameState) setClsState(CA_CINEMATIC);

        Con_Close();

        s_rawend = s_soundtime;

        return currentHandle;
    }
    Com_DPrintf("trFMV::play(), invalid RoQ ID\n");

    // close it: it never played, so leave the game state alone
    c.alterGameState = false;
    c.status = FMV_EOF;
    roqShutdown();
    return -1;
}

pub export fn CIN_SetExtents(handle: c_int, x: c_int, y: c_int, w: c_int, h: c_int) void {
    if (!validHandle(handle) or cinTable[@intCast(handle)].status == FMV_EOF) return;
    const c = &cinTable[@intCast(handle)];
    c.xpos = x;
    c.ypos = y;
    c.width = w;
    c.height = h;
    c.dirty = true;
}

pub export fn CIN_SetLooping(handle: c_int, loop: c_int) void {
    if (!validHandle(handle) or cinTable[@intCast(handle)].status == FMV_EOF) return;
    cinTable[@intCast(handle)].looping = loop != 0;
}

/// The 256x256 copy of a bigger frame for old cards.
var small: [256 * 256]u32 = @splat(0);

pub export fn CIN_DrawCinematic(handle: c_int) void {
    if (!validHandle(handle) or cinTable[@intCast(handle)].status == FMV_EOF) return;
    const c = &cinTable[@intCast(handle)];
    if (c.buf == 0) return;

    var x: f32 = @floatFromInt(c.xpos);
    var y: f32 = @floatFromInt(c.ypos);
    var w: f32 = @floatFromInt(c.width);
    var h: f32 = @floatFromInt(c.height);
    const buf = c.buf - 1;
    SCR_AdjustFrom640(&x, &y, &w, &h);

    if (c.dirty and (c.CIN_WIDTH != c.drawX or c.CIN_HEIGHT != c.drawY)) {
        const xm: usize = @intCast(@divTrunc(c.CIN_WIDTH, 256));
        const ym: usize = @intCast(@divTrunc(c.CIN_HEIGHT, 256));
        const ll: std.math.Log2Int(usize) = if (c.CIN_WIDTH == 512) 9 else 8;
        const bc3 = cin.linbuf[buf..];
        const bc2 = std.mem.sliceAsBytes(&small);

        if (xm == 2 and ym == 2) {
            var o: usize = 0;
            for (0..256) |iy| {
                const iiy = iy << 12;
                var ix: usize = 0;
                while (ix < 2048) : (ix += 8) {
                    for (ix..ix + 4) |ic| {
                        const sum = @as(u32, bc3[iiy + ic]) + bc3[iiy + 4 + ic] + bc3[iiy + 2048 + ic] + bc3[iiy + 2048 + 4 + ic];
                        bc2[o] = @truncate(sum >> 2);
                        o += 1;
                    }
                }
            }
        } else if (xm == 2 and ym == 1) {
            var o: usize = 0;
            for (0..256) |iy| {
                const iiy = iy << 11;
                var ix: usize = 0;
                while (ix < 2048) : (ix += 8) {
                    for (ix..ix + 4) |ic| {
                        const sum = @as(u32, bc3[iiy + ic]) + bc3[iiy + 4 + ic];
                        bc2[o] = @truncate(sum >> 1);
                        o += 1;
                    }
                }
            }
        } else {
            for (0..256) |iy| {
                for (0..256) |ix| {
                    const from = (((iy * ym) << ll) + ix * xm) * 4;
                    @memcpy(bc2[((iy << 8) + ix) * 4 ..][0..4], bc3[from..][0..4]);
                }
            }
        }
        drawStretchRaw(toInt(x), toInt(y), toInt(w), toInt(h), 256, 256, bc2.ptr, handle, 1);
        c.dirty = false;
        return;
    }

    drawStretchRaw(toInt(x), toInt(y), toInt(w), toInt(h), @intCast(c.drawX), @intCast(c.drawY), cin.linbuf[buf..].ptr, handle, @intFromBool(c.dirty));
    c.dirty = false;
}

pub export fn CL_PlayCinematic_f() void {
    var bits: c_int = CIN_system;

    Com_DPrintf("CL_PlayCinematic_f\n");
    if (clsState() == CA_CINEMATIC) SCR_StopCinematic();

    const arg = Cmd_Argv(1);
    const s = Cmd_Argv(2);

    if (s[0] == '1' or Q_stricmp(arg, "demoend.roq") == 0 or Q_stricmp(arg, "end.roq") == 0) bits |= CIN_hold;
    if (s[0] == '2') bits |= CIN_loop;

    S_StopAllSounds();

    CL_handle = CIN_PlayCinematic(arg, 0, 0, SCREEN_WIDTH, SCREEN_HEIGHT, bits);
    if (0 <= CL_handle) {
        // wait for first frame (load codebook and sound), but not past the
        // end: a looping video with no frame starts over for ever
        const restarts = roqRestarts;
        while (true) {
            SCR_RunCinematic();
            if (!(0 <= currentHandle and cur().buf == 0 and cur().status == FMV_PLAY and roqRestarts == restarts)) break;
        }
    }
}

pub export fn SCR_DrawCinematic() void {
    if (validHandle(CL_handle)) CIN_DrawCinematic(CL_handle);
}

pub export fn SCR_RunCinematic() void {
    if (validHandle(CL_handle)) _ = CIN_RunCinematic(CL_handle);
}

pub export fn SCR_StopCinematic() void {
    if (validHandle(CL_handle)) {
        _ = CIN_StopCinematic(CL_handle);
        S_StopAllSounds();
        CL_handle = -1;
    }
}

pub export fn CIN_UploadCinematic(handle: c_int) void {
    if (!validHandle(handle)) return;
    const c = &cinTable[@intCast(handle)];
    if (c.buf == 0) return;
    if (c.playonwalls <= 0 and c.dirty) {
        if (c.playonwalls == 0) {
            c.playonwalls = -1;
        } else if (c.playonwalls == -1) {
            c.playonwalls = -2;
        } else {
            c.dirty = false;
        }
    }
    uploadCinematic(256, 256, 256, 256, bufPtr(c), handle, @intFromBool(c.dirty));
    if (cl_inGameVideo.integer == 0 and c.playonwalls == 1) c.playonwalls -= 1;
}
