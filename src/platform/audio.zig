//! SDL3 sound output: replaces code/unix/sdl_snd.c (SNDDMA_*).
//!
//! The Q3 mixer paints into a ring buffer (`dma.buffer`) and asks where the
//! device's read cursor is (SNDDMA_GetDMAPos). SDL3 is stream based, so the
//! stream's "get" callback plays the role of the old audio callback: it
//! copies the requested bytes out of the ring and advances the cursor. The
//! callback runs with the stream lock held, which is also what
//! SNDDMA_BeginPainting/Submit take, so mixing and playback never overlap.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("c");
const eng = @import("engine.zig");

var s_sdlBits: ?*eng.Cvar = null;
var s_sdlSpeed: ?*eng.Cvar = null;
var s_sdlChannels: ?*eng.Cvar = null;
var s_sdlDevSamps: ?*eng.Cvar = null;
var s_sdlMixSamps: ?*eng.Cvar = null;
var s_khz: ?*eng.Cvar = null;

var stream: ?*c.SDL_AudioStream = null;
var ring: []u8 = &.{};
var bytes_per_sample: usize = 2;
/// Read cursor, in samples (not frames), as the mixer expects.
var dmapos = std.atomic.Value(c_int).init(0);
var inited = false;

fn audioCallback(userdata: ?*anyopaque, s: ?*c.SDL_AudioStream, additional: c_int, total: c_int) callconv(.c) void {
    _ = userdata;
    _ = total;
    if (!inited or ring.len == 0 or additional <= 0) return;

    var need: usize = cast(usize, additional);
    var pos: usize = cast(usize, dmapos.load(.monotonic)) * bytes_per_sample;
    while (0 < need) {
        if (ring.len <= pos) pos = 0;
        const n = @min(need, ring.len - pos);
        _ = c.SDL_PutAudioStreamData(s, ring.ptr + pos, cast(c_int, n));
        pos += n;
        need -= n;
    }
    if (ring.len <= pos) pos = 0;
    dmapos.store(cast(c_int, pos / bytes_per_sample), .monotonic);
}

/// The device rate for s_khz, which s_sdlSpeed 0 (its default) leaves the
/// rate to: as dmaHD's install notes map it for the other backends.
fn khzRate(khz: c_int) c_int {
    if (44 <= khz) return 44100;
    if (32 <= khz) return 32000;
    if (24 <= khz) return 24000;
    if (22 <= khz) return 22050;
    return 11025;
}

export fn SNDDMAHD_DevList() c_int {
    return 1;
}

export fn SNDDMA_Init() c_int {
    if (inited) return 1;
    eng.print("Initializing SDL3 audio driver...\n", .{});

    if (s_sdlBits == null) {
        s_sdlBits = eng.Cvar_Get("s_sdlBits", "16", eng.CVAR_ARCHIVE);
        s_sdlSpeed = eng.Cvar_Get("s_sdlSpeed", "0", eng.CVAR_ARCHIVE);
        s_sdlChannels = eng.Cvar_Get("s_sdlChannels", "2", eng.CVAR_ARCHIVE);
        s_sdlDevSamps = eng.Cvar_Get("s_sdlDevSamps", "0", eng.CVAR_ARCHIVE);
        s_sdlMixSamps = eng.Cvar_Get("s_sdlMixSamps", "0", eng.CVAR_ARCHIVE);
        s_khz = eng.Cvar_Get("s_khz", "44", eng.CVAR_ARCHIVE); // (the mixer's, and its default)
    }

    if (c.SDL_WasInit(c.SDL_INIT_AUDIO) == 0 and !c.SDL_InitSubSystem(c.SDL_INIT_AUDIO)) {
        eng.print("SDL_InitSubSystem(SDL_INIT_AUDIO) failed: {s}\n", .{c.SDL_GetError()});
        return 0;
    }
    eng.print("SDL audio driver is \"{s}\".\n", .{eng.cstr(c.SDL_GetCurrentAudioDriver(), "(UNKNOWN)")});

    var bits = eng.cvarInt(s_sdlBits);
    if (bits != 16 and bits != 8) bits = 16;
    var freq = eng.cvarInt(s_sdlSpeed);
    if (freq == 0) freq = khzRate(eng.cvarInt(s_khz));
    const channels: c_int = if (eng.cvarInt(s_sdlChannels) == 1) 1 else 2;

    var dev_frames = eng.cvarInt(s_sdlDevSamps);
    if (dev_frames <= 0) {
        dev_frames = if (freq <= 11025) 256 else if (freq <= 22050) 512 else if (freq <= 44100) 1024 else 2048;
    }
    // SDL3 has no `samples` field; the hint asks for the same device buffer
    // size the SDL 1.2 code requested, so latency stays the same.
    var hint_buf: [16]u8 = undefined;
    const hint = std.fmt.bufPrintSentinel(&hint_buf, "{d}", .{dev_frames}, 0) catch unreachable;
    _ = c.SDL_SetHint(c.SDL_HINT_AUDIO_DEVICE_SAMPLE_FRAMES, hint.ptr);

    const spec: c.SDL_AudioSpec = .{
        .format = if (bits == 16) c.SDL_AUDIO_S16 else c.SDL_AUDIO_U8,
        .channels = channels,
        .freq = freq,
    };
    const st = c.SDL_OpenAudioDeviceStream(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, audioCallback, null) orelse {
        eng.print("SDL_OpenAudioDeviceStream() failed: {s}\n", .{c.SDL_GetError()});
        c.SDL_QuitSubSystem(c.SDL_INIT_AUDIO);
        return 0;
    };
    eng.print("SDL_AudioSpec:\n  Format:   {s}\n  Freq:     {d}\n  Samples:  {d}\n  Channels: {d}\n", .{
        if (bits == 16) "AUDIO_S16" else "AUDIO_U8", freq, dev_frames, channels,
    });

    var mix = eng.cvarInt(s_sdlMixSamps);
    if (mix <= 0) mix = dev_frames * channels * 10;
    mix = cast(i32, std.math.ceilPowerOfTwo(u32, cast(u32, mix)) catch 65536);

    bytes_per_sample = cast(usize, @divExact(bits, 8));
    ring = std.heap.c_allocator.alloc(u8, cast(usize, mix) * bytes_per_sample) catch {
        eng.print("SNDDMA_Init: out of memory\n", .{});
        c.SDL_DestroyAudioStream(st);
        c.SDL_QuitSubSystem(c.SDL_INIT_AUDIO);
        return 0;
    };
    @memset(ring, 0);
    dmapos.store(0, .monotonic);
    eng.Glue_DmaSetup(bits, channels, mix, freq, ring.ptr);

    stream = st;
    inited = true;
    eng.print("Starting SDL audio callback...\n", .{});
    _ = c.SDL_ResumeAudioStreamDevice(st);
    eng.print("SDL audio initialized.\n", .{});
    return 1;
}

export fn SNDDMA_GetDMAPos() c_int {
    return dmapos.load(.monotonic);
}

export fn SNDDMA_Shutdown() void {
    eng.print("Closing SDL audio device...\n", .{});
    if (stream) |st| c.SDL_DestroyAudioStream(st); // stops the callback
    stream = null;
    inited = false;
    if (c.SDL_WasInit(c.SDL_INIT_AUDIO) != 0) c.SDL_QuitSubSystem(c.SDL_INIT_AUDIO);
    if (ring.len != 0) std.heap.c_allocator.free(ring);
    ring = &.{};
    eng.Glue_DmaClear();
    dmapos.store(0, .monotonic);
    eng.print("SDL audio device shut down.\n", .{});
}

export fn SNDDMA_BeginPainting() void {
    if (stream) |st| _ = c.SDL_LockAudioStream(st);
}

export fn SNDDMA_Submit() void {
    if (stream) |st| _ = c.SDL_UnlockAudioStream(st);
}
