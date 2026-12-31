//! The software sound mixer: Zig replacement for code/client/snd_dma.c and
//! snd_dmahd.c (dmaHD, by p5yc0runn3r), which was UrT's default sound.
//! snd_mix.c, snd_mem.c, snd_adpcm.c and snd_wavelet.c, the original
//! Quake III mixer and its compressed sounds, are dropped with it: the
//! mixer is always dmaHD.
//!
//! What it does, as the C did:
//! - Sounds are decoded by the codecs (snd_codec*.c), resampled once to the
//!   device rate with the chosen interpolation (dmaHD_interpolation), and
//!   kept as two halves: a high-passed copy and a low-passed one (the bass),
//!   so a sound can be painted with different treble and bass at each ear.
//! - Each update spatializes every playing sound for the listener, with
//!   one of dmaHD's mixers (dmaHD_mixer): 10 full 3D (hybrid HRTF: a delay
//!   and level for each ear, less treble from behind, bass by height),
//!   11 the same without the height, 20 dmaEX2 (with a reverb echo), 21
//!   dmaEX2 without it, 30 dmaEX (plain stereo panning).
//! - Or, with s_headphones, what a listener's ears would hear of each sound
//!   (ears.zig), whatever the mixer.
//! - It paints the channels, looping sounds and the music stream into a
//!   paint buffer and writes that into the device's ring (src/platform/
//!   audio.zig, SNDDMA_*).
//!
//! Exported for C: S_Base_Init (snd_main.c installs the soundInterface_t
//! it fills), dma (cl_avi.c, plat_glue.c), s_rawend, s_soundtime and
//! s_paintedtime (cl_cin.c).
//!
//! Differences from the C, each also made in the C that src/sound/
//! mixer_test.zig compares against (test/snd_ref.c):
//! - S_StartSound's check for a sound started twice within 30 ms walked
//!   ch[i] with ch also advancing, reading up to s_channels[190]; and its
//!   last-resort channel search started one past the end of s_channels.
//!   Both walk s_channels, as ioq3 later fixed them.
//! - An entity number outside 0..MAX_GENTITIES-1 is refused with ERR_DROP
//!   wherever one indexes loopSounds (the C let 1024 through, or didn't
//!   check).
//! - A sound with no samples fails to load (the C read before its data),
//!   and a sample index wraps by modulo (the C wrapped once, which is the
//!   same except for a one-sample sound, where it read past the end).
//! - The name tried first, name_dmahd.ext, has room for the 6 more
//!   characters (the C overflowed its 64 for a name of 58 or more).
//! - A volume table index below 0 (a distance past 2^31 wraps) reads entry
//!   0 (the C read before the table).
//! - The music reads rate/speed as many file samples as there is room for
//!   (the C read speed/rate as many, overfilling the raw buffer when the
//!   device rate is above the music's), and stops when no whole sample
//!   fits (the C read 0 bytes, took it for the end of the file and, for a
//!   looping track, restarted it forever: with the device rate below the
//!   music's, it hung).
//! Not in the reference, which can't do them:
//! - The ring is written in the device's format: 8- or 16-bit, mono or
//!   stereo (the C wrote 16-bit stereo whatever the device was).
//! - A float that doesn't fit an int (a wild cvar, say) saturates; the C
//!   converted it with undefined behaviour.
//! - A sound with a rate of 0 or less, or so long at the device rate that
//!   its size in bytes doesn't fit an int, is refused (the C divided by the
//!   rate, or allocated too little and wrote past it).
//! - A music stream or raw samples with a rate of 0 are ignored (the C
//!   divided by zero, or looped forever).
const std = @import("std");
const cast = @import("cast").cast;
const ears = @import("ears.zig");

pub const vec3 = [3]f32;

// ---- engine types (q_shared.h, snd_local.h, snd_codec.h) -------------------

pub const Cvar = extern struct {
    name: ?[*:0]u8,
    string: ?[*:0]u8,
    resetString: ?[*:0]u8,
    latchedString: ?[*:0]u8,
    flags: c_int,
    modified: c_int,
    modificationCount: c_int,
    value: f32,
    integer: c_int,
    next: ?*Cvar,
    hashNext: ?*Cvar,
};

pub const SndInfo = extern struct { rate: c_int, width: c_int, channels: c_int, samples: c_int, size: c_int, dataofs: c_int };
pub const SndStream = extern struct { codec: ?*anyopaque, file: c_int, info: SndInfo, length: c_int, pos: c_int, ptr: ?*anyopaque };

pub const SamplePair = extern struct { left: c_int, right: c_int };

pub const Sfx = extern struct {
    /// soundLength high-passed samples, then soundLength low-passed (bass)
    soundData: ?[*]i16,
    defaultSound: c_int,
    inMemory: c_int,
    soundCompressed: c_int,
    soundCompressionMethod: c_int,
    soundLength: c_int,
    soundChannels: c_int,
    soundName: [MAX_QPATH]u8,
    lastTimeUsed: c_int,
    next: ?*Sfx,
    weaponsound: c_int,
};

pub const Dma = extern struct {
    channels: c_int,
    samples: c_int, // mono samples in the buffer
    submission_chunk: c_int,
    samplebits: c_int,
    speed: c_int,
    buffer: ?[*]u8,
};

pub const LoopSound = extern struct {
    origin: vec3,
    velocity: vec3,
    sfx: ?*Sfx,
    mergeFrame: c_int,
    active: c_int,
    kill: c_int,
    doppler: c_int,
    dopplerScale: f32,
    oldDopplerScale: f32,
    framenum: c_int,
};

pub const ChSide = extern struct {
    vol: c_int, // leftvol / rightvol in the C's union
    offset: c_int,
    bassvol: c_int,
    bassoffset: c_int,
    reverbvol: c_int,
    reverboffset: c_int,
};

pub const Channel = extern struct {
    allocTime: c_int,
    startSample: c_int,
    entnum: c_int,
    entchannel: c_int,
    master_vol: c_int,
    dopplerScale: f32,
    oldDopplerScale: f32,
    origin: vec3,
    fixed_origin: c_int,
    thesfx: ?*Sfx,
    doppler: c_int,
    l: ChSide,
    r: ChSide,
    sodrot: vec3,
};

const Fn0 = *const fn () callconv(.c) void;
/// snd_local.h's soundInterface_t.
pub const SoundInterface = extern struct {
    Shutdown: ?Fn0,
    StartSound: ?*const fn (?*const vec3, c_int, c_int, c_int) callconv(.c) void,
    StartLocalSound: ?*const fn (c_int, c_int) callconv(.c) void,
    StartBackgroundTrack: ?*const fn (?[*:0]const u8, ?[*:0]const u8) callconv(.c) void,
    StopBackgroundTrack: ?Fn0,
    RawSamples: ?*const fn (c_int, c_int, c_int, c_int, ?[*]const u8, f32) callconv(.c) void,
    StopAllSounds: ?Fn0,
    ClearLoopingSounds: ?*const fn (c_int) callconv(.c) void,
    AddLoopingSound: ?*const fn (c_int, *const vec3, *const vec3, c_int) callconv(.c) void,
    AddRealLoopingSound: ?*const fn (c_int, *const vec3, *const vec3, c_int) callconv(.c) void,
    StopLoopingSound: ?*const fn (c_int) callconv(.c) void,
    Respatialize: ?*const fn (c_int, *const vec3, *const [3]vec3, c_int) callconv(.c) void,
    UpdateEntityPosition: ?*const fn (c_int, *const vec3) callconv(.c) void,
    Update: ?Fn0,
    DisableSounds: ?Fn0,
    BeginRegistration: ?Fn0,
    RegisterSound: ?*const fn ([*:0]const u8, c_int) callconv(.c) c_int,
    ClearSoundBuffer: ?Fn0,
    SoundInfo: ?Fn0,
    SoundList: ?Fn0,
};

const MAX_QPATH = 64;
pub const MAX_CHANNELS = 96;
pub const MAX_GENTITIES = 1024;
pub const MAX_SFX = 4096;
const LOOP_HASH = 128;
pub const MAX_RAW_SAMPLES = 16384;
const PAINTBUFFER_SIZE = 65536;
const MAX_SOUNDBYTES = 256 * 1024 * 1024;
const START_SAMPLE_IMMEDIATE: c_int = 0x7fffffff;
const MAX_DOPPLER_SCALE: f32 = 50.0;
const CHAN_ANNOUNCER = 7;
const ERR_FATAL = 0;
const ERR_DROP = 1;
const CVAR_ARCHIVE = 1;
const CVAR_CHEAT = 512;
/// dmaEX's attenuation: full volume within 80 units, then 0.0007 a unit.
const SOUND_FULLVOLUME = 80;
const SOUND_ATTENUATE: f32 = 0.0007;

// ---- the engine ------------------------------------------------------------------

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Milliseconds() c_int;
extern fn Cvar_Get(name: [*:0]const u8, value: [*:0]const u8, flags: c_int) *Cvar;
extern fn Cvar_Set(name: [*:0]const u8, value: [*:0]const u8) void;
extern fn Cmd_AddCommand(name: [*:0]const u8, f: Fn0) void;
extern fn Cmd_RemoveCommand(name: [*:0]const u8) void;
extern fn FS_FOpenFileRead(name: [*:0]const u8, file: ?*c_int, uniqueFile: c_int) c_int;
extern fn Q_stricmp(a: [*:0]const u8, b: [*:0]const u8) c_int;
extern fn Z_Free(p: ?*anyopaque) void;
extern fn VectorNormalize(v: *vec3) f32;
extern fn VectorRotate(in: *const vec3, matrix: *const [3]vec3, out: *vec3) void;
extern fn log10f(x: f32) f32;
extern fn tolower(c: c_int) c_int;

extern fn S_CodecLoad(name: [*:0]const u8, info: *SndInfo) ?[*]u8;
extern fn S_CodecOpenStream(name: [*:0]const u8) ?*SndStream;
extern fn S_CodecCloseStream(stream: *SndStream) void;
extern fn S_CodecReadStream(stream: *SndStream, bytes: c_int, buffer: *anyopaque) c_int;

extern fn SNDDMA_Init() c_int;
extern fn SNDDMAHD_DevList() c_int;
extern fn SNDDMA_GetDMAPos() c_int;
extern fn SNDDMA_Shutdown() void;
extern fn SNDDMA_BeginPainting() void;
extern fn SNDDMA_Submit() void;

extern fn CL_VideoRecording() c_int;
extern fn CL_WriteAVIAudioFrame(data: [*]const u8, size: c_int) void;
extern var cl_aviFrameRate: *Cvar;
/// The client's frame count (for looping sounds' Doppler) and the video
/// recorder's leftover sound time (code/client/client.h, translated).
const client = @import("client_c");

/// snd_main.c's.
extern var s_volume: *Cvar;
extern var s_musicVolume: *Cvar;
extern var s_doppler: *Cvar;

// ---- state ------------------------------------------------------------------------

pub export var dma: Dma = std.mem.zeroes(Dma);
pub export var s_soundtime: c_int = 0; // sample pairs
pub export var s_paintedtime: c_int = 0; // sample pairs
pub export var s_rawend: c_int = 0;
pub var s_rawsamples: [MAX_RAW_SAMPLES]SamplePair = std.mem.zeroes([MAX_RAW_SAMPLES]SamplePair);

pub var s_channels: [MAX_CHANNELS]Channel = std.mem.zeroes([MAX_CHANNELS]Channel);
pub var loop_channels: [MAX_CHANNELS]Channel = std.mem.zeroes([MAX_CHANNELS]Channel);
pub var numLoopChannels: c_int = 0;
/// The free channels: an index list in the order the C's pointer list had.
var free_head: c_int = -1;
var free_next: [MAX_CHANNELS]c_int = undefined;

pub var s_soundStarted: c_int = 0;
pub var s_soundMuted: c_int = 0;

pub var listener_number: c_int = 0;
var listener_origin: vec3 = .{ 0, 0, 0 };
var listener_axis: [3]vec3 = std.mem.zeroes([3]vec3);
var inwater: c_int = 0;

pub var s_knownSfx: [MAX_SFX]Sfx = std.mem.zeroes([MAX_SFX]Sfx);
pub var s_numSfx: c_int = 0;
var sfxHash: [LOOP_HASH]?*Sfx = @splat(null);

pub var loopSounds: [MAX_GENTITIES]LoopSound = std.mem.zeroes([MAX_GENTITIES]LoopSound);

pub var s_backgroundStream: ?*SndStream = null;
var s_backgroundLoop: [MAX_QPATH]u8 = @splat(0);

var s_khz: ?*Cvar = null;
var s_mixahead: *Cvar = undefined;
var s_mixPreStep: *Cvar = undefined;
var s_show: *Cvar = undefined;
var dmaHD_Mixer: *Cvar = undefined;
var dmaEX_StereoSeparation: *Cvar = undefined;
var dmaHD_Interpolation: *Cvar = undefined;
var s_headphones: *Cvar = undefined;

/// For s_headphones, how the listener hears a sound and how what was painted
/// last of it was heard: of the channels, and of the looping sounds by entity
const Listening = struct { now: ears.Heard = .{}, before: ears.Heard = .{} };
var heard: [MAX_CHANNELS]Listening = @splat(.{});
var loops_heard: [MAX_GENTITIES]Listening = @splat(.{});
/// whose each looping channel is
var loop_entity: [MAX_CHANNELS]usize = @splat(0);

pub var allocatedSoundMemory: c_int = 0;
pub var voltable: [256]f32 = undefined;
var tables_init = false;

var paintbuffer: [PAINTBUFFER_SIZE]SamplePair = undefined;
var snd_vol: c_int = 0;

// The C's function statics; they outlive a snd_restart, as there.
pub var gst_buffers: c_int = 0;
pub var gst_oldsamplepos: c_int = 0;
pub var mix_lastTime: c_int = 0;
pub var mix_lastsoundtime: c_int = -1;
var loopFrame: c_int = 0;
var musicVolume: f32 = 0.5;

// ---- helpers ------------------------------------------------------------------------

/// A float to int as C converts it, where the value fits (truncating);
/// where it doesn't, saturating (NaN is 0), which C leaves undefined.
fn toInt(x: anytype) c_int {
    const T = @TypeOf(x);
    if (x != x) return 0;
    if (x <= @as(T, -2147483648.0)) return std.math.minInt(c_int);
    if (@as(T, 2147483647.0) <= x) return std.math.maxInt(c_int);
    return cast(c_int, x);
}

fn f(i: c_int) f32 {
    return cast(f32, i);
}

fn d(x: anytype) f64 {
    return switch (@TypeOf(x)) {
        c_int => cast(f64, x),
        else => cast(f64, x),
    };
}

fn checkEntity(entityNum: c_int, what: [*:0]const u8) void {
    if (entityNum < 0 or MAX_GENTITIES <= entityNum) Com_Error(ERR_DROP, "%s: bad entitynum %i", what, entityNum);
}

fn volClamp(a: c_int) c_int {
    return std.math.clamp(a, 0, 255);
}

fn sampleClamp(a: c_int) i16 {
    return cast(i16, std.math.clamp(a, -32768, 32767));
}

/// SMPCLAMP on a float: the clamp is done in float, then converted.
fn sampleClampF(a: f32) i16 {
    if (a < -32768) return -32768;
    if (32767 < a) return 32767;
    return cast(i16, a);
}

// ---- channels -----------------------------------------------------------------------

fn channelFree(ch: *Channel) void {
    const i: c_int = cast(c_int, ch - &s_channels[0]);
    ch.thesfx = null;
    free_next[cast(usize, i)] = free_head;
    free_head = i;
}

fn channelMalloc() ?*Channel {
    if (free_head < 0) return null;
    const i: usize = cast(usize, free_head);
    free_head = free_next[i];
    s_channels[i].allocTime = Com_Milliseconds();
    return &s_channels[i];
}

/// All channels free, the last handed out first, as the C's list did.
fn channelSetup() void {
    s_channels = std.mem.zeroes([MAX_CHANNELS]Channel);
    free_next[0] = -1;
    for (1..MAX_CHANNELS) |i| free_next[i] = cast(c_int, i - 1);
    free_head = MAX_CHANNELS - 1;
    Com_DPrintf("Channel memory manager started\n");
}

// ---- the sound registry ----------------------------------------------------------------

fn hashName(name: [*:0]const u8) usize {
    var hash: c_long = 0;
    var i: c_int = 0;
    while (name[cast(usize, i)] != 0) : (i += 1) {
        const ch: c_char = @bitCast(name[cast(usize, i)]);
        var letter: c_char = @bitCast(@as(u8, @truncate(@as(c_uint, @bitCast(tolower(ch))))));
        if (letter == '.') break; // don't include extension
        if (letter == '\\') letter = '/';
        hash +%= @as(c_long, letter) *% (i + 119);
    }
    return cast(usize, hash & (LOOP_HASH - 1));
}

/// The sfx named, made if it isn't there.
fn findName(name: [*:0]const u8) *Sfx {
    if (name[0] == 0) Com_Error(ERR_FATAL, "S_FindName: empty name\n");
    if (MAX_QPATH <= std.mem.len(name)) Com_Error(ERR_FATAL, "Sound name too long: %s", name);

    const hash = hashName(name);
    var it = sfxHash[hash];
    while (it) |sfx| : (it = sfx.next) {
        if (Q_stricmp(name0(sfx), name) == 0) return sfx;
    }

    // a free sfx
    var i: c_int = 0;
    while (i < s_numSfx) : (i += 1) {
        if (s_knownSfx[cast(usize, i)].soundName[0] == 0) break;
    }
    if (i == s_numSfx) {
        if (s_numSfx == MAX_SFX) Com_Error(ERR_FATAL, "S_FindName: out of sfx_t");
        s_numSfx += 1;
    }
    const sfx = &s_knownSfx[cast(usize, i)];
    sfx.* = std.mem.zeroes(Sfx);
    const n = std.mem.len(name);
    @memcpy(sfx.soundName[0..n], name[0..n]);
    sfx.next = sfxHash[hash];
    sfxHash[hash] = sfx;
    return sfx;
}

fn memoryLoad(sfx: *Sfx) void {
    if (!loadSound(sfx)) sfx.defaultSound = 1;
    sfx.inMemory = 1;
}

fn name0(sfx: *const Sfx) [*:0]const u8 {
    return @ptrCast(&sfx.soundName);
}

fn handleOf(sfx: *const Sfx) c_int {
    return cast(c_int, sfx - &s_knownSfx[0]);
}

fn S_Base_RegisterSound(name: [*:0]const u8, compressed: c_int) callconv(.c) c_int {
    _ = compressed;
    if (s_soundStarted == 0) return 0;
    if (MAX_QPATH <= std.mem.len(name)) {
        Com_Printf("Sound name exceeds MAX_QPATH\n");
        return 0;
    }
    const sfx = findName(name);
    if (sfx.soundData != null) {
        if (sfx.defaultSound != 0) {
            Com_Printf("^3WARNING: could not find %s - using default\n", name0(sfx));
            return 0;
        }
        return handleOf(sfx);
    }
    sfx.inMemory = 0;
    sfx.soundCompressed = 0;
    memoryLoad(sfx);
    if (sfx.defaultSound != 0) {
        Com_Printf("^3WARNING: could not find %s - using default\n", name0(sfx));
        return 0;
    }
    return handleOf(sfx);
}

fn S_Base_BeginRegistration() callconv(.c) void {
    s_soundMuted = 0; // we can play again
    if (s_numSfx == 0) {
        s_numSfx = 0;
        s_knownSfx = std.mem.zeroes([MAX_SFX]Sfx);
        sfxHash = @splat(null);
        _ = S_Base_RegisterSound("sound/null.wav", 0);
    }
}

// ---- sound memory --------------------------------------------------------------------

fn freeOldestSound() void {
    var oldest = Com_Milliseconds();
    var used: usize = 0;
    var i: usize = 1;
    while (i < s_numSfx) : (i += 1) {
        const sfx = &s_knownSfx[i];
        if (sfx.inMemory != 0 and sfx.lastTimeUsed < oldest) {
            used = i;
            oldest = sfx.lastTimeUsed;
        }
    }
    const sfx = &s_knownSfx[used];
    Com_DPrintf("dmaHD_FreeOldestSound: freeing sound %s\n", name0(sfx));
    allocatedSoundMemory -%= (sfx.soundLength *% 2) *% 2;
    if (allocatedSoundMemory < 0) allocatedSoundMemory = 0;
    if (sfx.soundData) |p| std.c.free(p);
    sfx.inMemory = 0;
    sfx.soundData = null;
}

fn allocateSoundBuffer(samples: c_int) [*]i16 {
    const bytes = samples *% 2;
    while (0 < allocatedSoundMemory and MAX_SOUNDBYTES < allocatedSoundMemory +% bytes) freeOldestSound();
    if (MAX_SFX - 8 <= s_numSfx) freeOldestSound();
    var buffer: ?*anyopaque = null;
    while (true) {
        buffer = std.c.malloc(cast(usize, @max(bytes, 0)));
        if (buffer != null) break;
        freeOldestSound();
        if (allocatedSoundMemory <= 0) break;
    }
    const b = buffer orelse Com_Error(ERR_FATAL, "Out of Memory");
    allocatedSoundMemory +%= bytes;
    return @ptrCast(@alignCast(b));
}

// ---- loading and resampling ----------------------------------------------------------

/// How the samples of a file are stored.
const RawKind = enum { mono8, mono16, stereo8, stereo16 };
const Interpolation = enum { none, linear, cubic, hermite };

fn interpolateCubic(x0: f32, x1: f32, x2: f32, x3: f32, t: f32) f32 {
    const a0 = x3 - x2 - x0 + x1;
    const a1 = x0 - x1 - a0;
    const a2 = x2 - x0;
    const a3 = x1;
    return (a0 * (t * t * t)) + (a1 * (t * t)) + (a2 * t) + a3;
}

fn interpolateHermite4pt3oX(x0: f32, x1: f32, x2: f32, x3: f32, t: f32) f32 {
    const c0 = x1;
    const c1 = 0.5 * (x2 - x0);
    const c2 = x0 - (2.5 * x1) + (2 * x2) - (0.5 * x3);
    const c3 = (0.5 * (x3 - x0)) + (1.5 * (x1 - x2));
    return (((((c3 * t) + c2) * t) + c1) * t) + c0;
}

fn normalizeSamplePosition(t_in: f32, samples: c_int) f32 {
    var t = t_in;
    if (samples == 0) return t;
    while (t < 0.0) t += f(samples);
    while (f(samples) <= t) t -= f(samples);
    return t;
}

/// The samples of a file, made mono.
fn SourceSamples(comptime kind: RawKind) type {
    return struct {
        data: [*]const u8,
        count: c_int,

        const Self = @This();

        inline fn at(s: Self, i: usize) c_int {
            const p: [*]align(1) const i16 = @ptrCast(s.data);
            return switch (kind) {
                .mono8 => (@as(c_int, s.data[i]) - 128) * 256,
                .mono16 => std.mem.littleToNative(i16, p[i]),
                .stereo8 => @divTrunc((@as(c_int, s.data[i * 2]) - 128) * 256 + (@as(c_int, s.data[i * 2 + 1]) - 128) * 256, 2),
                .stereo16 => @divTrunc(@as(c_int, std.mem.littleToNative(i16, p[i * 2])) + std.mem.littleToNative(i16, p[i * 2 + 1]), 2),
            };
        }

        /// `n` samples from `first` on; before the start is the end, and
        /// after the end the start.
        inline fn some(s: Self, comptime n: usize, first: c_int) [n]c_int {
            var out: [n]c_int = undefined;
            if (0 <= first and first < s.count - @as(c_int, n - 1)) {
                const i = cast(usize, first);
                inline for (0..n) |k| out[k] = s.at(i + k);
            } else {
                inline for (0..n) |k| out[k] = s.at(cast(usize, @mod(first + @as(c_int, k), s.count)));
            }
            return out;
        }

        /// The sound at a position between samples: as `way` makes it, and
        /// the nearest sample.
        inline fn between(s: Self, comptime way: Interpolation, position: f32) struct { c_int, c_int } {
            const t = normalizeSamplePosition(position, s.count);
            const x = toInt(t);
            const part = decimalPart(t);
            const p = s.some(4, x - 1);
            const nearest = p[if (0.5 < part) 2 else 1];
            return .{
                switch (way) {
                    .none => nearest,
                    .linear => toInt(((f(p[2]) - f(p[1])) * part) + f(p[1])), // no clamp needed for linear
                    .cubic => sampleClamp(toInt(interpolateCubic(f(p[0]), f(p[1]), f(p[2]), f(p[3]), part))),
                    .hermite => sampleClamp(toInt(interpolateHermite4pt3oX(f(p[0]), f(p[1]), f(p[2]), f(p[3]), part))),
                },
                nearest,
            };
        }
    };
}

/// a - (float)(int)a
fn decimalPart(a: f32) f32 {
    return a - f(toInt(a));
}

var interpolation: Interpolation = .hermite;

/// Resamples to the device rate: soundLength high-passed samples, then as
/// many low-passed (the bass).
fn resampleSfx(sfx: *Sfx, channels: c_int, inrate: c_int, inwidth: c_int, data: [*]const u8) void {
    const stepscale = f(inrate) / f(dma.speed);
    const outcount = toInt(f(sfx.soundLength) / stepscale);

    const buffer = allocateSoundBuffer(outcount *% 2);
    sfx.weaponsound = @intFromBool(std.mem.eql(u8, sfx.soundName[0..14], "sound/weapons/"));

    const kind: RawKind = if (channels == 2)
        (if (inwidth == 2) .stereo16 else .stereo8)
    else
        (if (inwidth == 2) .mono16 else .mono8);

    // a loop of its own for each kind and way: this is most of the time that
    // loading sounds takes
    switch (kind) {
        inline else => |k| switch (interpolation) {
            inline else => |way| resampleAs(way, SourceSamples(k){ .data = data, .count = sfx.soundLength }, stepscale, outcount, buffer),
        },
    }
    sfx.soundData = buffer;
    sfx.soundLength = outcount;
}

fn resampleAs(comptime way: Interpolation, from: anytype, stepscale: f32, outcount: c_int, buffer: [*]i16) void {
    var idx_smp: f32 = -(stepscale * 4.0);
    const first = from.between(way, idx_smp);
    idx_smp += stepscale;

    // high pass
    var hp_last: f32 = f(first[0]);
    var hp_lastsample: f32 = hp_last;
    const hp_a: f32 = 0.95;
    // low pass
    const n = cast(usize, @max(outcount, 0));
    var lp_last: f32 = f(first[1]);
    const lp_a: f32 = 0.03;
    const lp_inva: f32 = 1 - lp_a;

    for (buffer[0..n], buffer[n .. 2 * n]) |*high, *low| {
        const raw, const nearest = from.between(way, idx_smp);
        const sample = f(raw);
        idx_smp += stepscale;

        const hp_data = hp_a * (hp_last + sample - hp_lastsample);
        high.* = sampleClampF(hp_data);
        hp_last = hp_data;
        hp_lastsample = sample;

        const lp_data = lp_a * f(nearest) + lp_inva * lp_last;
        low.* = sampleClampF(lp_data);
        lp_last = lp_data;
    }
}

/// Loads the sound, from name_dmahd.ext when there is one.
fn loadSound(sfx: *Sfx) bool {
    // player specific sounds are never directly loaded
    if (sfx.soundName[0] == '*') return false;

    const name = std.mem.sliceTo(&sfx.soundName, 0);
    var hd_name: [MAX_QPATH + 8]u8 = @splat(0);
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    var n: usize = 0;
    for (name[0..dot]) |ch| {
        hd_name[n] = ch;
        n += 1;
    }
    for ("_dmahd") |ch| {
        hd_name[n] = ch;
        n += 1;
    }
    for (name[dot..]) |ch| {
        hd_name[n] = ch;
        n += 1;
    }

    var info: SndInfo = undefined;
    const data = if (FS_FOpenFileRead(@ptrCast(&hd_name), null, 1) == 1)
        S_CodecLoad(@ptrCast(&hd_name), &info) orelse return false
    else
        S_CodecLoad(name0(sfx), &info) orelse return false;

    Com_DPrintf("Loading sound: %s", name0(sfx));
    if (info.width == 1) Com_DPrintf(" [8 bit -> 16 bit]");
    if (info.rate != dma.speed) Com_DPrintf(" [%d Hz -> %d Hz]", info.rate, dma.speed);
    Com_DPrintf("\n");

    if (info.samples <= 0) { // nothing to resample (the C read before the data)
        Z_Free(data);
        return false;
    }
    // more than all sounds together may take, as with a rate of a few samples
    // a second: the size in bytes was past an int's range, and what was
    // allocated too small (and with a rate of 0 the C divided by it)
    if (info.rate <= 0 or MAX_SOUNDBYTES / 4 < d(f(info.samples)) * d(f(dma.speed)) / d(f(info.rate))) {
        Com_Printf("^3WARNING: %s: a sound of %i samples at %i a second is too long\n", name0(sfx), info.samples, info.rate);
        Z_Free(data);
        return false;
    }

    sfx.lastTimeUsed = Com_Milliseconds() +% 1;
    sfx.soundCompressionMethod = 0;
    sfx.soundLength = info.samples;
    sfx.soundData = null;
    resampleSfx(sfx, info.channels, info.rate, info.width, data + cast(usize, info.dataofs));
    Z_Free(data);
    return true;
}

fn initTables() void {
    if (tables_init) return;
    for (&voltable, 0..) |*v, i| {
        const x: f32 = cast(f32, cast(f64, i) * (9.0 / 256.0) + 1.0);
        v.* = cast(f32, 1.0 - @as(f64, log10f(x)));
    }
    tables_init = true;
}

// ---- starting sounds -------------------------------------------------------------------

fn S_Base_StartSound(origin: ?*const vec3, entityNum: c_int, entchannel: c_int, sfxHandle: c_int) callconv(.c) void {
    if (s_soundStarted == 0 or s_soundMuted != 0) return;
    if (origin == null) checkEntity(entityNum, "S_StartSound");
    if (sfxHandle < 0 or s_numSfx <= sfxHandle) {
        Com_Printf("^3S_StartSound: handle %i out of range\n", sfxHandle);
        return;
    }
    const sfx = &s_knownSfx[cast(usize, sfxHandle)];
    if (sfx.inMemory == 0) memoryLoad(sfx);
    if (s_show.integer == 1) Com_Printf("%i : %s\n", s_paintedtime, name0(sfx));

    const time = Com_Milliseconds();

    // pick a channel to play on
    const allowed: c_int = if (entityNum == listener_number) 32 else 16;
    var inplay: c_int = 0;
    for (&s_channels) |*ch| {
        if (ch.entnum == entityNum and ch.thesfx == sfx) {
            if (time -% ch.allocTime < 30) return; // started twice
            inplay += 1;
        }
    }
    if (allowed < inplay) return;

    sfx.lastTimeUsed = time;

    const ch = channelMalloc() orelse blk: {
        var oldest = sfx.lastTimeUsed;
        var chosen: ?usize = null;
        for (&s_channels, 0..) |*c, i| {
            if (c.entnum != listener_number and c.entnum == entityNum and c.allocTime < oldest and c.entchannel != CHAN_ANNOUNCER) {
                oldest = c.allocTime;
                chosen = i;
            }
        }
        if (chosen == null) {
            for (&s_channels, 0..) |*c, i| {
                if (c.entnum != listener_number and c.allocTime < oldest and c.entchannel != CHAN_ANNOUNCER) {
                    oldest = c.allocTime;
                    chosen = i;
                }
            }
            if (chosen == null) {
                if (s_channels[0].entnum == listener_number) {
                    for (&s_channels, 0..) |*c, i| {
                        if (c.allocTime < oldest) {
                            oldest = c.allocTime;
                            chosen = i;
                        }
                    }
                }
                if (chosen == null) {
                    Com_Printf("dropping sound\n");
                    return;
                }
            }
        }
        const c = &s_channels[chosen.?];
        c.allocTime = sfx.lastTimeUsed;
        break :blk c;
    };

    heard[ch - &s_channels[0]] = .{};
    if (origin) |o| {
        ch.origin = o.*;
        ch.fixed_origin = 1;
    } else {
        ch.fixed_origin = 0;
    }
    ch.master_vol = 127;
    ch.entnum = entityNum;
    ch.thesfx = sfx;
    ch.startSample = START_SAMPLE_IMMEDIATE;
    ch.entchannel = entchannel;
    ch.l.vol = ch.master_vol; // till the next spatialize
    ch.r.vol = ch.master_vol;
    ch.doppler = 0;
}

fn S_Base_StartLocalSound(sfxHandle: c_int, channelNum: c_int) callconv(.c) void {
    if (s_soundStarted == 0 or s_soundMuted != 0) return;
    if (sfxHandle < 0 or s_numSfx <= sfxHandle) {
        Com_Printf("^3S_StartLocalSound: handle %i out of range\n", sfxHandle);
        return;
    }
    S_Base_StartSound(null, listener_number, channelNum, sfxHandle);
}

/// Silence, before file access, so the sound doesn't stutter.
fn S_Base_ClearSoundBuffer() callconv(.c) void {
    if (s_soundStarted == 0) return;
    loopSounds = std.mem.zeroes([MAX_GENTITIES]LoopSound);
    loop_channels = std.mem.zeroes([MAX_CHANNELS]Channel);
    numLoopChannels = 0;
    channelSetup();
    s_rawend = 0;

    const clear: u8 = if (dma.samplebits == 8) 0x80 else 0;
    SNDDMA_BeginPainting();
    if (dma.buffer) |b| @memset(b[0..cast(usize, @divTrunc(dma.samples *% dma.samplebits, 8))], clear);
    SNDDMA_Submit();
}

fn S_Base_StopAllSounds() callconv(.c) void {
    if (s_soundStarted == 0) return;
    S_Base_StopBackgroundTrack();
    S_Base_ClearSoundBuffer();
}

fn S_Base_DisableSounds() callconv(.c) void {
    S_Base_StopAllSounds();
    s_soundMuted = 1;
}

// ---- looping sounds --------------------------------------------------------------------

fn S_Base_StopLoopingSound(entityNum: c_int) callconv(.c) void {
    checkEntity(entityNum, "S_StopLoopingSound");
    const loop = &loopSounds[cast(usize, entityNum)];
    loop.active = 0;
    loop.kill = 0;
}

fn S_Base_ClearLoopingSounds(killall: c_int) callconv(.c) void {
    for (&loopSounds, 0..) |*loop, i| {
        if (killall != 0 or loop.kill == 1 or (loop.sfx != null and loop.sfx.?.soundLength == 0)) {
            loop.kill = 0;
            S_Base_StopLoopingSound(cast(c_int, i));
        }
    }
    numLoopChannels = 0;
}

fn lengthSquared(v: vec3) f32 {
    return v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
}

fn distanceSquared(a: vec3, b: vec3) f32 {
    return lengthSquared(.{ a[0] - b[0], a[1] - b[1], a[2] - b[2] });
}

/// For each frame's entities: a sound looping at the entity (3D).
fn S_Base_AddLoopingSound(entityNum: c_int, origin: *const vec3, velocity: *const vec3, sfxHandle: c_int) callconv(.c) void {
    if (s_soundStarted == 0 or s_soundMuted != 0) return;
    if (sfxHandle < 0 or s_numSfx <= sfxHandle) {
        Com_Printf("^3S_AddLoopingSound: handle %i out of range\n", sfxHandle);
        return;
    }
    checkEntity(entityNum, "S_AddLoopingSound");
    const sfx = &s_knownSfx[cast(usize, sfxHandle)];
    if (sfx.inMemory == 0) memoryLoad(sfx);
    if (sfx.soundLength == 0) Com_Error(ERR_DROP, "%s has length 0", name0(sfx));

    const loop = &loopSounds[cast(usize, entityNum)];
    loop.origin = origin.*;
    loop.velocity = velocity.*;
    loop.active = 1;
    loop.kill = 1;
    loop.doppler = 0;
    loop.oldDopplerScale = 1.0;
    loop.dopplerScale = 1.0;
    loop.sfx = sfx;

    if (s_doppler.integer != 0 and 0.0 < d(lengthSquared(velocity.*))) {
        loop.doppler = 1;
        const listener = &loopSounds[cast(usize, listener_number)];
        const lena = distanceSquared(listener.origin, loop.origin);
        const out: vec3 = .{ loop.origin[0] + loop.velocity[0], loop.origin[1] + loop.velocity[1], loop.origin[2] + loop.velocity[2] };
        const lenb = distanceSquared(listener.origin, out);
        if (loop.framenum +% 1 != client.cls.framecount) {
            loop.oldDopplerScale = 1.0;
        } else {
            loop.oldDopplerScale = loop.dopplerScale;
        }
        loop.dopplerScale = lenb / (lena * 100);
        if (d(loop.dopplerScale) <= 1.0) {
            loop.doppler = 0; // don't bother doing the math
        } else if (MAX_DOPPLER_SCALE < loop.dopplerScale) {
            loop.dopplerScale = MAX_DOPPLER_SCALE;
        }
    }
    loop.framenum = client.cls.framecount;
}

/// For each frame's entities: a sound looping all around (a sphere).
fn S_Base_AddRealLoopingSound(entityNum: c_int, origin: *const vec3, velocity: *const vec3, sfxHandle: c_int) callconv(.c) void {
    if (s_soundStarted == 0 or s_soundMuted != 0) return;
    if (sfxHandle < 0 or s_numSfx <= sfxHandle) {
        Com_Printf("^3S_AddRealLoopingSound: handle %i out of range\n", sfxHandle);
        return;
    }
    checkEntity(entityNum, "S_AddRealLoopingSound");
    const sfx = &s_knownSfx[cast(usize, sfxHandle)];
    if (sfx.inMemory == 0) memoryLoad(sfx);
    if (sfx.soundLength == 0) Com_Error(ERR_DROP, "%s has length 0", name0(sfx));
    const loop = &loopSounds[cast(usize, entityNum)];
    loop.origin = origin.*;
    loop.velocity = velocity.*;
    loop.sfx = sfx;
    loop.active = 1;
    loop.kill = 0;
    loop.doppler = 0;
}

fn S_Base_UpdateEntityPosition(entityNum: c_int, origin: *const vec3) callconv(.c) void {
    checkEntity(entityNum, "S_UpdateEntityPosition");
    loopSounds[cast(usize, entityNum)].origin = origin.*;
}

// ---- raw samples and music ---------------------------------------------------------------

/// Streamed samples (music, cinematics) into the raw buffer.
fn S_Base_RawSamples(samples: c_int, rate: c_int, width: c_int, channels: c_int, data_in: ?[*]const u8, volume: f32) callconv(.c) void {
    if (s_soundStarted == 0 or s_soundMuted != 0) return;
    const data = data_in orelse return;
    var intVolume = toInt(256 * volume);

    if (s_rawend < s_soundtime) {
        Com_DPrintf("S_RawSamples: resetting minimum: %i < %i\n", s_rawend, s_soundtime);
        s_rawend = s_soundtime;
    }

    const scale = f(rate) / f(dma.speed);
    if (!(0 < scale)) return; // the C looped forever

    const s16: [*]align(1) const i16 = @ptrCast(data);
    const s8: [*]const c_char = @ptrCast(data);
    const put = struct {
        fn put(l: c_int, r: c_int) void {
            const dst: usize = cast(usize, s_rawend & (MAX_RAW_SAMPLES - 1));
            s_rawend +%= 1;
            s_rawsamples[dst] = .{ .left = l, .right = r };
        }
    }.put;

    if (channels == 2 and width == 2) {
        if (d(scale) == 1.0) { // optimized case
            var i: usize = 0;
            while (i < samples) : (i += 1) put(@as(c_int, s16[i * 2]) *% intVolume, @as(c_int, s16[i * 2 + 1]) *% intVolume);
        } else {
            var i: c_int = 0;
            while (true) : (i += 1) {
                const src = toInt(f(i) * scale);
                if (samples <= src) break;
                const s: usize = cast(usize, src);
                put(@as(c_int, s16[s * 2]) *% intVolume, @as(c_int, s16[s * 2 + 1]) *% intVolume);
            }
        }
    } else if (channels == 1 and width == 2) {
        var i: c_int = 0;
        while (true) : (i += 1) {
            const src = toInt(f(i) * scale);
            if (samples <= src) break;
            const s: usize = cast(usize, src);
            put(@as(c_int, s16[s]) *% intVolume, @as(c_int, s16[s]) *% intVolume);
        }
    } else if (channels == 2 and width == 1) {
        intVolume *%= 256;
        var i: c_int = 0;
        while (true) : (i += 1) {
            const src = toInt(f(i) * scale);
            if (samples <= src) break;
            const s: usize = cast(usize, src);
            put(@as(c_int, s8[s * 2]) *% intVolume, @as(c_int, s8[s * 2 + 1]) *% intVolume);
        }
    } else if (channels == 1 and width == 1) {
        intVolume *%= 256;
        var i: c_int = 0;
        while (true) : (i += 1) {
            const src = toInt(f(i) * scale);
            if (samples <= src) break;
            const s: usize = cast(usize, src);
            put((@as(c_int, data[s]) - 128) *% intVolume, (@as(c_int, data[s]) - 128) *% intVolume);
        }
    }

    if (s_soundtime +% MAX_RAW_SAMPLES < s_rawend) Com_DPrintf("S_RawSamples: overflowed %i > %i\n", s_rawend, s_soundtime);
}

fn S_Base_StopBackgroundTrack() callconv(.c) void {
    const stream = s_backgroundStream orelse return;
    S_CodecCloseStream(stream);
    s_backgroundStream = null;
    s_rawend = 0;
}

fn S_Base_StartBackgroundTrack(intro_in: ?[*:0]const u8, loop_in: ?[*:0]const u8) callconv(.c) void {
    const intro: [*:0]const u8 = intro_in orelse "";
    const loop: [*:0]const u8 = if (loop_in == null or loop_in.?[0] == 0) intro else loop_in.?;
    Com_DPrintf("S_StartBackgroundTrack( %s, %s )\n", intro, loop);
    if (intro[0] == 0) return;

    const n = @min(std.mem.len(loop), MAX_QPATH - 1);
    @memmove(s_backgroundLoop[0..n], loop[0..n]);
    s_backgroundLoop[n] = 0;

    // close the background track, but DON'T reset s_rawend when
    // restarting the same track
    if (s_backgroundStream) |s| {
        S_CodecCloseStream(s);
        s_backgroundStream = null;
    }
    s_backgroundStream = S_CodecOpenStream(intro) orelse {
        Com_Printf("^3WARNING: couldn't open music file %s\n", intro);
        return;
    };
    const info = s_backgroundStream.?.info;
    if (info.channels != 2 or info.rate != 22050) Com_Printf("^3WARNING: music file %s is not 22k stereo\n", intro);
}

fn updateBackgroundTrack() void {
    var stream = s_backgroundStream orelse return;

    musicVolume = (musicVolume + (s_musicVolume.value * 2)) / 4.0;
    if (musicVolume <= 0) return; // don't bother playing anything

    if (s_rawend < s_soundtime) s_rawend = s_soundtime;

    var raw: [30000]u8 = undefined;
    var looped_at: ?c_int = null;
    while (s_rawend < s_soundtime +% MAX_RAW_SAMPLES) {
        const frame = stream.info.width *% stream.info.channels;
        if (stream.info.rate <= 0 or frame <= 0 or dma.speed <= 0) { // the C divided by zero
            S_Base_StopBackgroundTrack();
            return;
        }
        const bufferSamples = MAX_RAW_SAMPLES - (s_rawend -% s_soundtime);
        var fileSamples = @divTrunc(bufferSamples *% stream.info.rate, dma.speed);
        if (fileSamples <= 0) return; // as full as it gets
        var fileBytes = fileSamples *% frame;
        // (an int compared with sizeof: a negative count is too big too)
        if (fileBytes < 0 or raw.len < fileBytes) {
            fileBytes = raw.len;
            fileSamples = @divTrunc(fileBytes, frame);
        }

        const r = S_CodecReadStream(stream, fileBytes, &raw);
        if (r < fileBytes) {
            fileBytes = r;
            fileSamples = @divTrunc(r, frame);
        }

        if (0 < r) {
            S_Base_RawSamples(fileSamples, stream.info.rate, stream.info.width, stream.info.channels, &raw, musicVolume);
        } else if (s_backgroundLoop[0] != 0 and looped_at != s_rawend) { // loop
            looped_at = s_rawend;
            S_CodecCloseStream(stream);
            s_backgroundStream = null;
            var name: [MAX_QPATH]u8 = s_backgroundLoop;
            S_Base_StartBackgroundTrack(@ptrCast(&name), @ptrCast(&name));
            stream = s_backgroundStream orelse return;
        } else {
            // the end, or nothing in all of the file that can be played: the
            // C read an empty or 24-bit one again and again, forever
            if (looped_at == s_rawend) Com_Printf("^3WARNING: nothing to play in music file %s\n", @as([*:0]const u8, @ptrCast(&s_backgroundLoop)));
            S_Base_StopBackgroundTrack();
            return;
        }
    }
}

// ---- spatialization --------------------------------------------------------------------------

fn spatializeReset(ch: *Channel) void {
    ch.sodrot = .{ 0, 0, 0 };
    ch.l = std.mem.zeroes(ChSide);
    ch.r = std.mem.zeroes(ChSide);
}

/// int *= double, as C does it.
fn scaleBy(v: *c_int, by: f64) void {
    v.* = toInt(d(v.*) * by);
}

fn calcVol(ch: *const Channel, dist: c_int, iattenuation: c_int) c_int {
    var idx = @divTrunc(dist, iattenuation);
    if (255 < idx) idx = 255;
    if (idx < 0) idx = 0; // (only a wrapped distance; the C read before the table)
    const tmp = toInt(f(ch.master_vol) * voltable[cast(usize, idx)]);
    return if (tmp < 0) 0 else tmp;
}

fn calcSampleOffset(dist: c_int, shift: u5) c_int {
    return (dist *% dma.speed) >> shift;
}

fn sub3(a: vec3, b: vec3) vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

/// Mixers 10 and 11: a delay and a level at each ear, less treble from
/// behind, and (10) more bass from below.
fn spatializeHHRTF(so: *const vec3, ch: *Channel) void {
    var iattenuation: c_int = if (inwater != 0) 2 else 6;
    const ismpshift: u5 = if (inwater != 0) 19 else 17;
    // weapon sounds would be very loud
    if (ch.thesfx) |s| {
        if (s.weaponsound != 0) iattenuation *= 2;
    }

    const sod = sub3(so.*, listener_origin);
    VectorRotate(&sod, &listener_axis, &ch.sodrot);

    // the ears, about 20 cm apart
    const lol: vec3 = .{ 0.0, 40, 0.0 };
    const lor: vec3 = .{ 0.0, -40, 0.0 };
    var sodl = sub3(ch.sodrot, lol);
    var sodr = sub3(ch.sodrot, lor);

    _ = VectorNormalize(&ch.sodrot);
    var distl = toInt(VectorNormalize(&sodl));
    var distr = toInt(VectorNormalize(&sodr));
    // close enough to be at full volume?
    if (distl < 80) distl = 0;
    if (distr < 80) distr = 0;

    // The delay: 384 units are a metre, sound goes 340.29 m/s (2^17
    // units of 1/speed s); 1484 m/s in water (2^19).
    ch.l.offset = calcSampleOffset(distl, ismpshift);
    ch.r.offset = calcSampleOffset(distr, ismpshift);
    ch.l.vol = calcVol(ch, distl, iattenuation);
    ch.l.bassvol = ch.l.vol;
    ch.r.vol = calcVol(ch, distr, iattenuation);
    ch.r.bassvol = ch.r.vol;

    if (distl != 0 or distr != 0) {
        // from the right: inside the head of the left ear
        if (ch.sodrot[1] < 0) scaleBy(&ch.l.vol, 1.0 + d(ch.sodrot[1] * 0.7));
        // from the left
        if (0 < ch.sodrot[1]) scaleBy(&ch.r.vol, 1.0 - d(ch.sodrot[1] * 0.7));

        // from behind
        if (ch.sodrot[0] < 0) {
            scaleBy(&ch.l.vol, 1.0 + d(ch.sodrot[0] * 0.05));
            scaleBy(&ch.r.vol, 1.0 + d(ch.sodrot[0] * 0.05));
            const t: f32 = f(dma.speed) * 0.001;
            ch.l.offset = toInt(f(ch.l.offset) - t);
            ch.r.offset = toInt(f(ch.r.offset) + t);
        }

        if (dmaHD_Mixer.integer == 10) {
            // from above, less bass; from below, more
            scaleBy(&ch.l.bassvol, d(1 - ch.sodrot[2]) * 0.5);
            scaleBy(&ch.r.bassvol, d(1 - ch.sodrot[2]) * 0.5);
        }
    }
    scaleBy(&ch.l.vol, 0.5);
    scaleBy(&ch.r.vol, 0.5);
    if (inwater != 0) { // keep the bass in water
        scaleBy(&ch.l.vol, 0.2);
        scaleBy(&ch.r.vol, 0.2);
    }
}

/// Mixers 20 and 21: panning, bass by height, and (20) a reverb echo.
fn spatializeEX2(so: *const vec3, ch: *Channel) void {
    var iattenuation: c_int = if (inwater != 0) 2 else 6;
    const ismpshift: u5 = if (inwater != 0) 19 else 17;
    if (ch.thesfx) |s| {
        if (s.weaponsound != 0) iattenuation *= 2;
    }

    var sod = sub3(so.*, listener_origin);
    VectorRotate(&sod, &listener_axis, &ch.sodrot);
    _ = VectorNormalize(&ch.sodrot);
    var dist = toInt(VectorNormalize(&sod));
    if (dist < 0) dist = 0;

    ch.l.offset = calcSampleOffset(dist, ismpshift);
    var vol = calcVol(ch, dist, iattenuation);
    ch.l.vol = vol;
    ch.r.vol = vol;
    ch.l.bassvol = vol;

    const dot: f32 = -ch.sodrot[1];
    scaleBy(&ch.l.vol, 0.5 * (1.0 - d(dot)));
    scaleBy(&ch.r.vol, 0.5 * (1.0 + d(dot)));

    if (ch.fixed_origin != 0) {
        // reverberation
        dist +%= 768;
        ch.l.reverboffset = calcSampleOffset(dist, ismpshift);
        vol = calcVol(ch, dist, iattenuation);
        ch.l.reverbvol = vol;
        ch.r.reverbvol = vol;
        scaleBy(&ch.l.reverbvol, 0.5 * (1.0 + d(dot)));
        scaleBy(&ch.r.reverbvol, 0.5 * (1.0 - d(dot)));

        if (ch.sodrot[0] < 0) { // from behind: less treble
            scaleBy(&ch.l.vol, 1.0 + d(ch.sodrot[0]) * 0.5);
            scaleBy(&ch.r.vol, 1.0 + d(ch.sodrot[0]) * 0.5);
        } else { // from the front: the reverb at one ear
            if (ch.sodrot[1] < 0) {
                ch.r.reverbvol = 0;
            } else if (0 < ch.sodrot[1]) {
                ch.l.reverbvol = 0;
            }
        }
        scaleBy(&ch.l.bassvol, d(1 - ch.sodrot[2]) * 0.5);
    } else {
        scaleBy(&ch.l.bassvol, 0.5); // keep the overall volume
    }

    if (inwater != 0) {
        scaleBy(&ch.l.vol, 0.2);
        scaleBy(&ch.r.vol, 0.2);
    }
}

/// Mixer 30: stereo panning with distance attenuation.
fn spatializeEX(origin: *const vec3, ch: *Channel) void {
    var source_vec = sub3(origin.*, listener_origin);
    var dist = VectorNormalize(&source_vec);
    dist -= SOUND_FULLVOLUME;
    if (dist < 0) dist = 0; // close enough to be at full volume
    dist *= SOUND_ATTENUATE;

    VectorRotate(&source_vec, &listener_axis, &ch.sodrot);

    var dot: f32 = -ch.sodrot[1];
    dot *= dmaEX_StereoSeparation.value;

    var rscale: f32 = cast(f32, 0.5 * (1.0 + d(dot)));
    var lscale: f32 = cast(f32, 0.5 * (1.0 - d(dot)));
    if (rscale < 0) rscale = 0;
    if (lscale < 0) lscale = 0;

    var scale: f32 = cast(f32, (1.0 - d(dist)) * d(rscale));
    var tmp = toInt(f(ch.master_vol) * scale);
    ch.r.vol = if (tmp < 0) 0 else tmp;

    scale = cast(f32, (1.0 - d(dist)) * d(lscale));
    tmp = toInt(f(ch.master_vol) * scale);
    ch.l.vol = if (tmp < 0) 0 else tmp;
}

fn spatializeOrigin(so: *const vec3, ch: *Channel) void {
    switch (dmaHD_Mixer.integer) {
        10, 11 => spatializeHHRTF(so, ch),
        20, 21 => spatializeEX2(so, ch),
        30 => spatializeEX(so, ch),
        else => {},
    }
}

fn headphones() bool {
    return s_headphones.integer != 0 and dma.channels == 2;
}

/// How the listener hears a sound with s_headphones: as far, as loud and as
/// late as with mixer 10
fn listen(so: *const vec3, ch: *const Channel) ears.Heard {
    const sod = sub3(so.*, listener_origin);
    var from: vec3 = undefined;
    VectorRotate(&sod, &listener_axis, &from);
    const dist = VectorNormalize(&from);
    if (dist == 0) from = .{ 1, 0, 0 };
    var attenuation: c_int = if (inwater != 0) 2 else 6;
    if (ch.thesfx) |s| {
        if (s.weaponsound != 0) attenuation *= 2;
    }
    const far = if (dist < 80) 0 else toInt(dist);
    const vol = f(volClamp(calcVol(ch, far, attenuation))) * 0.5;
    return .{
        .on = true,
        .from = from,
        .away = @min(dist / 40, 1),
        .treble = if (inwater != 0) vol * 0.2 else vol, // water keeps the bass
        .bass = vol,
        .delay = calcSampleOffset(far, if (inwater != 0) 19 else 17),
    };
}

/// The power of a sound's loudest 50 ms, 1 being as loud as can be: silenced
/// shots are recorded much quieter than others, and steps quieter still
fn loudestPart(sfx: *const Sfx) f32 {
    const data = sfx.soundData orelse return 0;
    const length = cast(usize, @max(sfx.soundLength, 0));
    const part = cast(usize, @max(@divTrunc(dma.speed, 20), 1));
    var most: f32 = 0;
    var from: usize = 0;
    while (from < length) : (from += part) {
        const n = @min(part, length - from);
        var sum: f32 = 0;
        for (data[from..][0..n], data[length + from ..][0..n]) |treble, bass| {
            const s = (f(treble) + f(bass)) / 32768.0;
            sum += s * s;
        }
        most = @max(most, sum / cast(f32, part));
    }
    return most;
}

/// The levels between which a sound is hardly heard and loud, in dB
const faint = -38.0;
const full = -10.0;

/// How loud the listener hears the last sound an entity started on one of its
/// channels, 0 to 1 (before s_volume), and from where; 0 if it isn't played,
/// can hardly be heard or is the listener's own.  For the hints on the screen.
export fn S_HowLoud(entity: c_int, entchannel: c_int, from: *vec3) f32 {
    if (s_soundStarted == 0 or s_soundMuted != 0 or entity == listener_number) return 0;
    var last: ?*const Channel = null;
    for (&s_channels) |*ch| {
        if (ch.thesfx == null or ch.entnum != entity or ch.entchannel != entchannel) continue;
        if (last == null or last.?.allocTime <= ch.allocTime) last = ch;
    }
    const ch = last orelse return 0;
    const origin = if (ch.fixed_origin != 0) ch.origin else loopSounds[cast(usize, ch.entnum)].origin;
    from.* = sub3(origin, listener_origin);
    var unit = from.*;
    const dist = VectorNormalize(&unit);
    var attenuation: c_int = if (inwater != 0) 2 else 6;
    if (ch.thesfx.?.weaponsound != 0) attenuation *= 2;
    const vol = f(volClamp(calcVol(ch, if (dist < 80) 0 else toInt(dist), attenuation))) / 127.0;
    const level = 10 * log10f(vol * vol * loudestPart(ch.thesfx.?) + 1e-9);
    return std.math.clamp((level - faint) / (full - faint), 0, 1);
}

/// The file of a sound; empty if there is no such sound
export fn S_SoundName(sfx: c_int) [*:0]const u8 {
    return if (sfx < 0 or s_numSfx <= sfx) "" else name0(&s_knownSfx[cast(usize, sfx)]);
}

/// The looping sounds, each in a channel of its own.
fn addLoopSounds() void {
    numLoopChannels = 0;
    const time = Com_Milliseconds();
    loopFrame +%= 1;
    for (&loopSounds, &loops_heard, 0..) |*loop, *l, entity| {
        l.now = .{};
        if (loop.active == 0) l.before = .{};
        if (MAX_CHANNELS <= numLoopChannels) continue;
        // (already merged into an earlier sound: dmaHD never merges)
        if (loop.active == 0 or loop.mergeFrame == loopFrame) continue;

        const ch = &loop_channels[cast(usize, numLoopChannels)];
        spatializeReset(ch);
        ch.fixed_origin = 1;
        ch.master_vol = if (loop.kill != 0) 127 else 90; // 3D / sphere
        spatializeOrigin(&loop.origin, ch);
        if (headphones()) l.now = listen(&loop.origin, ch);

        loop.sfx.?.lastTimeUsed = time;

        ch.master_vol = 127;
        ch.l.vol = volClamp(ch.l.vol);
        ch.r.vol = volClamp(ch.r.vol);
        ch.l.bassvol = volClamp(ch.l.bassvol);
        ch.r.bassvol = volClamp(ch.r.bassvol);
        ch.thesfx = loop.sfx;
        ch.doppler = 0;
        loop_entity[cast(usize, numLoopChannels)] = entity;
        numLoopChannels += 1;
    }
}

/// The listener moved: respatializes every playing sound.
fn dmaHD_Respatialize(entityNum: c_int, head: *const vec3, axis: *const [3]vec3, in_water: c_int) callconv(.c) void {
    if (s_soundStarted == 0 or s_soundMuted != 0) return;
    checkEntity(entityNum, "S_Respatialize");
    inwater = in_water;
    listener_number = entityNum;
    listener_origin = head.*;
    listener_axis = axis.*;

    if (headphones()) ears.prepare(dma.speed);
    for (&s_channels, &heard) |*ch, *h| {
        h.now = .{};
        if (ch.thesfx == null) continue;
        spatializeReset(ch);
        if (ch.entnum == listener_number) {
            // the view entity is always at full volume
            ch.l.vol = ch.master_vol;
            ch.r.vol = ch.master_vol;
            ch.l.bassvol = ch.master_vol;
            ch.r.bassvol = ch.master_vol;
            switch (dmaHD_Mixer.integer) {
                10, 11, 20, 21 => if (inwater != 0) {
                    scaleBy(&ch.l.vol, 0.2);
                    scaleBy(&ch.r.vol, 0.2);
                },
                else => {},
            }
        } else {
            const origin = if (ch.fixed_origin != 0) ch.origin else loopSounds[cast(usize, ch.entnum)].origin;
            spatializeOrigin(&origin, ch);
            if (headphones()) h.now = listen(&origin, ch);
        }
    }
    addLoopSounds();
}

// ---- painting --------------------------------------------------------------------------

// The channels are added up with left and right apart, which the processor
// does many samples at a time; joinSides adds them to the paint buffer.
var left_side: [PAINTBUFFER_SIZE]c_int = undefined;
var right_side: [PAINTBUFFER_SIZE]c_int = undefined;

/// Adds samples at a volume (256 is all of it) to one side.
fn addSamples(out: []c_int, samples: [*]const i16, vol: c_int) void {
    const N = 8;
    const V = @Vector(N, c_int);
    const by: V = @splat(vol);
    var i: usize = 0;
    while (i + N <= out.len) : (i += N) {
        const x: @Vector(N, i16) = samples[i..][0..N].*;
        const sum: V = out[i..][0..N].*;
        out[i..][0..N].* = sum +% ((@as(V, x) *% by) >> @splat(8));
    }
    while (i < out.len) : (i += 1) out[i] +%= (@as(c_int, samples[i]) *% vol) >> 8;
}

fn joinSides(span: usize) void {
    for (paintbuffer[0..span], left_side[0..span], right_side[0..span]) |*pair, l, r| {
        pair.left +%= l;
        pair.right +%= r;
    }
}

/// One ear's treble and bass (mixers 10, 11).
fn paintHHRTF(ch: *const Channel, sc: *const Sfx, count_in: c_int, sampleOffset: c_int, bufferOffset: c_int, chan: usize) void {
    if (snd_vol <= 0) return;
    const chs = if (chan == 0) &ch.l else &ch.r;
    var count = count_in;
    var so = sampleOffset -% chs.offset;
    if (so < 0) {
        count +%= so;
        so = 0;
    }
    if (sc.soundLength <= so +% count) count = sc.soundLength -% so;
    if (count <= 0) return;

    const data = sc.soundData.?;
    const side = if (chan == 0) &left_side else &right_side;
    const out = side[cast(usize, bufferOffset)..][0..cast(usize, count)];
    const o: usize = cast(usize, so);
    if (0 < chs.bassvol) addSamples(out, data + cast(usize, sc.soundLength) + o, chs.bassvol *% snd_vol);
    if (0 < chs.vol) addSamples(out, data + o, chs.vol *% snd_vol);
}

/// Mixers 20 and 21.
fn paintEX2(ch: *const Channel, sc: *const Sfx, count_in: c_int, sampleOffset: c_int, bufferOffset: c_int) void {
    if (snd_vol <= 0) return;
    var count = count_in;
    var so = sampleOffset -% ch.l.offset;
    if (so < 0) {
        count +%= so;
        so = 0;
    }
    if (sc.soundLength < so +% count) count = sc.soundLength -% so;
    if (count <= 0) return;

    const data = sc.soundData.?;
    const left = left_side[cast(usize, bufferOffset)..];
    const right = right_side[cast(usize, bufferOffset)..];
    const len: usize = cast(usize, sc.soundLength);

    if (0 < ch.l.bassvol) { // the bass, at both ears
        const samples = data + len + cast(usize, so);
        const lvol = ch.l.bassvol *% snd_vol;
        addSamples(left[0..cast(usize, count)], samples, lvol);
        addSamples(right[0..cast(usize, count)], samples, lvol);
    }
    if (0 < ch.l.vol or 0 < ch.r.vol) { // the treble
        const samples = data + cast(usize, so);
        var lvol = ch.l.vol *% snd_vol;
        var rvol = ch.r.vol *% snd_vol;
        if (ch.fixed_origin != 0 and ch.sodrot[0] < 0) { // behind the viewer?
            if (ch.l.vol < ch.r.vol) lvol = -%lvol else rvol = -%rvol;
        }
        addSamples(left[0..cast(usize, count)], samples, lvol);
        addSamples(right[0..cast(usize, count)], samples, rvol);
    }
    if (0 < ch.l.reverbvol or 0 < ch.r.reverbvol) { // the treble's echo
        so = sampleOffset -% ch.l.reverboffset;
        if (so < 0) {
            count +%= so;
            so = 0;
        }
        if (sc.soundLength < so +% count) count = sc.soundLength -% so;
        if (0 < count) {
            const samples = data + cast(usize, so);
            const lvol = ch.l.reverbvol *% snd_vol;
            const rvol = ch.r.reverbvol *% snd_vol;
            addSamples(left[0..cast(usize, count)], samples, lvol);
            addSamples(right[0..cast(usize, count)], samples, rvol);
        }
    }
}

/// Mixer 30.
fn paintEX(ch: *const Channel, sc: *const Sfx, count_in: c_int, sampleOffset: c_int, bufferOffset: c_int) void {
    if (snd_vol <= 0) return;
    var count = count_in;
    var so = sampleOffset -% ch.l.offset;
    if (so < 0) {
        count +%= so;
        so = 0;
    }
    if (sc.soundLength < so +% count) count = sc.soundLength -% so;
    if (count <= 0) return;
    if (ch.l.vol <= 0 and ch.r.vol <= 0) return;

    const data = sc.soundData.?;
    const samples = data + cast(usize, so);
    const bsamples = data + cast(usize, sc.soundLength) + cast(usize, so);
    var lvol = ch.l.vol *% snd_vol;
    var rvol = ch.r.vol *% snd_vol;
    if (ch.fixed_origin != 0 and ch.sodrot[0] < 0) { // behind the viewer?
        if (lvol < rvol) lvol = -%lvol else rvol = -%rvol;
    }
    const left = left_side[cast(usize, bufferOffset)..][0..cast(usize, count)];
    const right = right_side[cast(usize, bufferOffset)..][0..cast(usize, count)];
    addSamples(left, samples, lvol);
    addSamples(left, bsamples, lvol);
    addSamples(right, samples, rvol);
    addSamples(right, bsamples, rvol);
}

fn paintChannel(ch: *Channel, sc: *const Sfx, count: c_int, sampleOffset: c_int, bufferOffset: c_int) void {
    switch (dmaHD_Mixer.integer) {
        10, 11 => {
            paintHHRTF(ch, sc, count, sampleOffset, bufferOffset, 0);
            paintHHRTF(ch, sc, count, sampleOffset, bufferOffset, 1);
        },
        20 => paintEX2(ch, sc, count, sampleOffset, bufferOffset),
        21 => {
            ch.l.reverbvol = 0; // no reverb
            ch.r.reverbvol = 0;
            paintEX2(ch, sc, count, sampleOffset, bufferOffset);
        },
        30 => paintEX(ch, sc, count, sampleOffset, bufferOffset),
        else => {},
    }
}

/// A sound as the listener's ears hear it, up to the end of the paint buffer
fn paintHeard(h: *Listening, sc: *const Sfx, loops: bool, at: c_int, out: []SamplePair) void {
    if (sc.soundData) |data| {
        const source: ears.Source = .{ .data = data, .length = cast(usize, @max(sc.soundLength, 0)), .loops = loops };
        ears.paint(h.now, h.before, source, at, f(snd_vol) / 256, @ptrCast(out));
    }
    h.before = h.now;
}

fn writeFrames(comptime channels: usize, comptime Sample: type, from: []const c_int, to: [*]u8) void {
    const out: [*]align(1) Sample = @ptrCast(to);
    for (0..from.len / 2 * channels) |i| {
        const v: i16 = if (channels == 2)
            sampleClamp(from[i] >> 8)
        else
            cast(i16, @divTrunc(@as(c_int, sampleClamp(from[i * 2] >> 8)) + sampleClamp(from[i * 2 + 1] >> 8), 2));
        out[i] = if (Sample == i16) v else cast(u8, (@as(c_int, v) >> 8) + 128);
    }
}

/// The paint buffer into the device's ring, in its format, up to endtime.
fn transferPaintBuffer(endtime: c_int) void {
    const buf = dma.buffer orelse return;
    const channels: usize = if (dma.channels == 1) 1 else 2;
    const bytes: usize = if (dma.samplebits == 8) 1 else 2;
    const frames = @divTrunc(dma.samples, cast(c_int, channels));
    const src: [*]const c_int = @ptrCast(&paintbuffer);
    var p: usize = 0;
    var t = s_paintedtime;
    while (t < endtime) {
        const lpos = t & (frames - 1); // the ring wraps
        var count = frames - lpos;
        if (endtime < t +% count) count = endtime -% t;
        const n: usize = cast(usize, count);
        const at = cast(usize, lpos) * channels * bytes;
        const out = buf + at;
        const from = src[p..][0 .. n * 2];
        p += n * 2;
        switch (channels * 2 + bytes) {
            2 + 1 => writeFrames(1, u8, from, out),
            2 + 2 => writeFrames(1, i16, from, out),
            4 + 1 => writeFrames(2, u8, from, out),
            else => writeFrames(2, i16, from, out),
        }
        t +%= count;
        if (CL_VideoRecording() != 0) CL_WriteAVIAudioFrame(out, cast(c_int, n * channels * bytes));
    }
}

/// For the test: paints pair into frames start..end of the ring.
pub fn testTransfer(pair: SamplePair, start: c_int, end: c_int) [*]u8 {
    @memset(paintbuffer[0..cast(usize, end - start)], pair);
    const saved = s_paintedtime;
    defer s_paintedtime = saved;
    s_paintedtime = start;
    transferPaintBuffer(end);
    return dma.buffer.?;
}

fn paintChannels(endtime: c_int) void {
    snd_vol = toInt(s_volume.value * 256);

    while (s_paintedtime < endtime) {
        // the paint buffer may take more than one fill
        var end = endtime;
        if (PAINTBUFFER_SIZE <= endtime -% s_paintedtime) end = s_paintedtime +% PAINTBUFFER_SIZE;
        const span: usize = cast(usize, end -% s_paintedtime);

        // the music, or silence
        if (s_rawend < s_paintedtime) {
            @memset(paintbuffer[0..span], .{ .left = 0, .right = 0 });
        } else {
            const stop = if (end < s_rawend) end else s_rawend;
            var i = s_paintedtime;
            while (i < stop) : (i += 1) {
                paintbuffer[cast(usize, i -% s_paintedtime)] = s_rawsamples[cast(usize, i & (MAX_RAW_SAMPLES - 1))];
            }
            while (i < end) : (i += 1) paintbuffer[cast(usize, i -% s_paintedtime)] = .{ .left = 0, .right = 0 };
        }

        // the channels
        @memset(left_side[0..span], 0);
        @memset(right_side[0..span], 0);
        for (&s_channels, &heard) |*ch, *h| {
            const sc = ch.thesfx orelse continue;
            if (sc.soundData == null) continue; // freed to make room while it played
            const sampleOffset = s_paintedtime -% ch.startSample;
            if (h.now.on) {
                paintHeard(h, sc, false, sampleOffset, paintbuffer[0..span]);
                continue;
            }
            h.before = .{};
            var count = end -% s_paintedtime;
            if (sc.soundLength <= sampleOffset +% count) count = sc.soundLength -% sampleOffset;
            if (0 < count) paintChannel(ch, sc, count, sampleOffset, 0);
        }

        // the looping sounds, from the top when they reach the end
        for (loop_channels[0..cast(usize, numLoopChannels)], loop_entity[0..cast(usize, numLoopChannels)]) |*ch, entity| {
            const sc = ch.thesfx orelse continue;
            if (sc.soundData == null or sc.soundLength == 0) continue;
            const h = &loops_heard[entity];
            if (h.now.on) {
                paintHeard(h, sc, true, s_paintedtime, paintbuffer[0..span]);
                continue;
            }
            h.before = .{};
            var ltime = s_paintedtime;
            while (true) {
                const sampleOffset = @rem(ltime, sc.soundLength);
                var count = end -% ltime;
                if (sc.soundLength <= sampleOffset +% count) count = sc.soundLength -% sampleOffset;
                if (0 < count) {
                    paintChannel(ch, sc, count, sampleOffset, ltime -% s_paintedtime);
                    ltime +%= count;
                }
                if (end <= ltime) break;
            }
        }

        joinSides(span);
        transferPaintBuffer(end);
        s_paintedtime = end;
    }
}

// ---- the clock and the update ------------------------------------------------------------------

/// The sound time from the device's position in its ring.
fn getSoundtime() void {
    const fullsamples = @divTrunc(dma.samples, dma.channels);

    if (CL_VideoRecording() != 0) { // a fixed step per video frame
        const fps = @min(cl_aviFrameRate.value, 1000.0);
        const remainder = &client.clc.aviSoundFrameRemainder;
        const frameDuration = @max(f(dma.speed) / fps, 1.0) + remainder.*;
        const msec = toInt(frameDuration);
        s_soundtime +%= msec;
        remainder.* = frameDuration - f(msec);
        return;
    }

    // (it can miscount if the ring wrapped twice between updates)
    const samplepos = SNDDMA_GetDMAPos();
    if (samplepos < gst_oldsamplepos) {
        gst_buffers +%= 1; // the ring wrapped
        if (0x40000000 < s_paintedtime) {
            // time to chop things off to avoid 32 bit limits
            gst_buffers = 0;
            s_paintedtime = fullsamples;
            S_Base_StopAllSounds();
        }
    }
    gst_oldsamplepos = samplepos;

    s_soundtime = gst_buffers *% fullsamples +% @divTrunc(samplepos, dma.channels);

    if (dma.submission_chunk < 256) {
        s_paintedtime = toInt(f(s_soundtime) + s_mixPreStep.value * f(dma.speed));
    } else {
        s_paintedtime = s_soundtime +% dma.submission_chunk;
    }
}

/// Frees the channels that have finished and starts the new ones.
fn scanChannelStarts() void {
    for (&s_channels, &heard) |*ch, *h| {
        const sfx = ch.thesfx orelse continue;
        if (ch.startSample == START_SAMPLE_IMMEDIATE) {
            ch.startSample = s_paintedtime;
            continue;
        }
        const late: c_int = if (h.now.on) ears.tail(h.now) else 0; // (at the ears)
        if (ch.startSample +% sfx.soundLength +% late <= s_paintedtime) channelFree(ch);
    }
}

fn updateMix() void {
    if (s_soundStarted == 0 or s_soundMuted != 0) return;
    const thisTime = Com_Milliseconds();

    getSoundtime();
    if (s_soundtime <= mix_lastsoundtime) return;
    mix_lastsoundtime = s_soundtime;

    scanChannelStarts();

    var sane = thisTime -% mix_lastTime; // ms since the last mix
    if (sane < 8) sane = 8;
    const op = toInt(d(f(dma.speed *% sane)) * 0.001); // samples for that
    var mixahead = toInt(f(dma.speed) * s_mixahead.value);
    if (mixahead < op) mixahead = op;

    // mix ahead of the current position, never more than the whole ring
    var endtime: u32 = @bitCast(s_soundtime +% mixahead);
    const samps: u32 = @bitCast(dma.samples >> @intCast(dma.channels - 1));
    if (samps < endtime -% @as(u32, @bitCast(s_soundtime))) endtime = @as(u32, @bitCast(s_soundtime)) +% samps;

    SNDDMA_BeginPainting();
    paintChannels(@bitCast(endtime));
    SNDDMA_Submit();
    mix_lastTime = thisTime;
}

fn dmaHD_Update() callconv(.c) void {
    if (s_soundStarted == 0 or s_soundMuted != 0) return;
    updateBackgroundTrack();
    updateMix();
}

// ---- commands, init and shutdown -----------------------------------------------------------------

fn dmaHD_SoundInfo() callconv(.c) void {
    Com_Printf("\n");
    Com_Printf("dmaHD 3D software sound engine by p5yc0runn3r\n");
    if (s_soundStarted == 0) {
        Com_Printf(" Engine not started.\n");
    } else {
        switch (dmaHD_Mixer.integer) {
            10 => Com_Printf(" dmaHD full 3D sound mixer [10]\n"),
            11 => Com_Printf(" dmaHD planar 3D sound mixer [11]\n"),
            20 => Com_Printf(" dmaEX2 sound mixer [20]\n"),
            21 => Com_Printf(" dmaEX2 sound mixer with no reverb [21]\n"),
            30 => Com_Printf(" dmaEX sound mixer [30]\n"),
            else => {},
        }
        Com_Printf(" %d ch / %d Hz / %d bps\n", dma.channels, dma.speed, dma.samplebits);
        if (0 < s_numSfx or 0 < allocatedSoundMemory) {
            Com_Printf(" %d sounds in %.2f MiB\n", s_numSfx, d(f(allocatedSoundMemory) / 1048576.0));
        } else {
            Com_Printf(" No sounds loaded yet.\n");
        }
    }
    Com_Printf("\n");
}

fn dmaHD_SoundList() callconv(.c) void {
    Com_Printf("\n");
    Com_Printf("dmaHD HRTF sound engine by p5yc0runn3r\n");
    if (0 < s_numSfx or 0 < allocatedSoundMemory) {
        for (s_knownSfx[0..cast(usize, s_numSfx)]) |*sfx| {
            const mark: [*:0]const u8 = if (sfx.inMemory != 0) "" else "!";
            Com_Printf(" %s %.2f KiB %s\n", name0(sfx), d(f(sfx.soundLength) / 1024.0), mark);
        }
        Com_Printf(" %d sounds in %.2f MiB\n", s_numSfx, d(f(allocatedSoundMemory) / 1048576.0));
    } else {
        Com_Printf(" No sounds loaded yet.\n");
    }
    Com_Printf("\n");
}

fn S_dmaHD_devlist() callconv(.c) void {
    _ = SNDDMAHD_DevList();
}

/// With the device goes its rate, for which the sounds were made.  The C kept
/// them, but not how to find them: each snd_restart loaded all of them again
/// beside the old ones, until there was no room for another name.
fn forgetSounds() void {
    S_Base_StopBackgroundTrack();
    s_channels = std.mem.zeroes(@TypeOf(s_channels));
    loop_channels = std.mem.zeroes(@TypeOf(loop_channels));
    numLoopChannels = 0;
    loopSounds = std.mem.zeroes(@TypeOf(loopSounds));
    for (s_knownSfx[0..cast(usize, s_numSfx)]) |*sfx| {
        if (sfx.soundData) |p| std.c.free(p);
        sfx.* = std.mem.zeroes(Sfx);
    }
    s_numSfx = 0;
    sfxHash = @splat(null);
    allocatedSoundMemory = 0;
}

fn S_Base_Shutdown() callconv(.c) void {
    if (s_soundStarted == 0) return;
    SNDDMA_Shutdown();
    s_soundStarted = 0;
    forgetSounds();
    Cmd_RemoveCommand("s_info");
    Cmd_RemoveCommand("s_devlist");
}

/// Starts the device and fills in the sound interface (snd_main.c's si).
pub export fn S_Base_Init(si: ?*SoundInterface) c_int {
    const s = si orelse return 0;

    s_khz = Cvar_Get("s_khz", "44", CVAR_ARCHIVE);
    s_mixahead = Cvar_Get("s_mixahead", "0.2", CVAR_ARCHIVE);
    s_mixPreStep = Cvar_Get("s_mixPreStep", "0.05", CVAR_ARCHIVE);
    s_show = Cvar_Get("s_show", "0", CVAR_CHEAT);
    _ = Cvar_Get("s_testsound", "0", CVAR_CHEAT);
    _ = Cvar_Get("s_dev", "", CVAR_ARCHIVE);
    _ = Cvar_Get("s_alttabmute", "0", CVAR_ARCHIVE);

    Cmd_AddCommand("s_devlist", S_dmaHD_devlist);

    if (SNDDMA_Init() == 0) return 0;
    s_soundStarted = 1;
    s_soundMuted = 1;
    sfxHash = @splat(null);
    s_soundtime = 0;
    s_paintedtime = 0;
    S_Base_StopAllSounds();

    s.* = .{
        .Shutdown = S_Base_Shutdown,
        .StartSound = S_Base_StartSound,
        .StartLocalSound = S_Base_StartLocalSound,
        .StartBackgroundTrack = S_Base_StartBackgroundTrack,
        .StopBackgroundTrack = S_Base_StopBackgroundTrack,
        .RawSamples = S_Base_RawSamples,
        .StopAllSounds = S_Base_StopAllSounds,
        .ClearLoopingSounds = S_Base_ClearLoopingSounds,
        .AddLoopingSound = S_Base_AddLoopingSound,
        .AddRealLoopingSound = S_Base_AddRealLoopingSound,
        .StopLoopingSound = S_Base_StopLoopingSound,
        .Respatialize = dmaHD_Respatialize,
        .UpdateEntityPosition = S_Base_UpdateEntityPosition,
        .Update = dmaHD_Update,
        .DisableSounds = S_Base_DisableSounds,
        .BeginRegistration = S_Base_BeginRegistration,
        .RegisterSound = S_Base_RegisterSound,
        .ClearSoundBuffer = S_Base_ClearSoundBuffer,
        .SoundInfo = dmaHD_SoundInfo,
        .SoundList = dmaHD_SoundList,
    };

    // dmaHD (dmaHD_enable is no longer read: it is always on)
    dmaHD_Mixer = Cvar_Get("dmaHD_mixer", "10", CVAR_ARCHIVE);
    switch (dmaHD_Mixer.integer) {
        10, 11, 20, 21, 30 => {},
        else => {
            Cvar_Set("dmaHD_Mixer", "10");
            dmaHD_Mixer = Cvar_Get("dmaHD_mixer", "10", CVAR_ARCHIVE);
        },
    }
    dmaEX_StereoSeparation = Cvar_Get("dmaEX_StereoSeparation", "0.9", CVAR_ARCHIVE);
    if (d(dmaEX_StereoSeparation.value) < 0.1) {
        Cvar_Set("dmaEX_StereoSeparation", "0.1");
        dmaEX_StereoSeparation = Cvar_Get("dmaEX_StereoSeparation", "0.9", CVAR_ARCHIVE);
    } else if (2.0 < dmaEX_StereoSeparation.value) {
        Cvar_Set("dmaEX_StereoSeparation", "2.0");
        dmaEX_StereoSeparation = Cvar_Get("dmaEX_StereoSeparation", "0.9", CVAR_ARCHIVE);
    }
    s_headphones = Cvar_Get("s_headphones", "0", CVAR_ARCHIVE);
    dmaHD_Interpolation = Cvar_Get("dmaHD_interpolation", "3", CVAR_ARCHIVE);
    interpolation = switch (dmaHD_Interpolation.integer) {
        0 => .none,
        1 => .linear,
        2 => .cubic,
        else => .hermite,
    };
    initTables();
    return 1;
}
