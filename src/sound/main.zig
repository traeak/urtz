//! The sound system's entry points: Zig replacement for code/client/
//! snd_main.c.  S_Init sets up the codecs and the mixer (src/sound/
//! mixer.zig, through the soundInterface_t S_Base_Init fills), and each
//! S_* call the client makes goes on to the mixer.  Also the console's
//! play, music, s_list, s_stop and s_info.
//!
//! OpenAL is gone: the C chose it with s_useOpenAL, and s_backend is now
//! always "base".  Otherwise as the C, which src/sound/main_test.zig
//! compares against (code/client/snd_main.c, its OpenAL branch removed).
const std = @import("std");

const vec3 = [3]f32;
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
    AddLoopingSound: ?*const fn (c_int, ?*const vec3, ?*const vec3, c_int) callconv(.c) void,
    AddRealLoopingSound: ?*const fn (c_int, ?*const vec3, ?*const vec3, c_int) callconv(.c) void,
    StopLoopingSound: ?*const fn (c_int) callconv(.c) void,
    Respatialize: ?*const fn (c_int, ?*const vec3, ?*const [3]vec3, c_int) callconv(.c) void,
    UpdateEntityPosition: ?*const fn (c_int, ?*const vec3) callconv(.c) void,
    Update: ?Fn0,
    DisableSounds: ?Fn0,
    BeginRegistration: ?Fn0,
    RegisterSound: ?*const fn (?[*:0]const u8, c_int) callconv(.c) c_int,
    ClearSoundBuffer: ?Fn0,
    SoundInfo: ?Fn0,
    SoundList: ?Fn0,
};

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

const CVAR_ARCHIVE = 1;
const CVAR_ROM = 64;
const ERR_FATAL = 0;
const CHAN_LOCAL_SOUND = 6;

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Cvar_Get(name: [*:0]const u8, value: [*:0]const u8, flags: c_int) ?*Cvar;
extern fn Cvar_Set(name: [*:0]const u8, value: [*:0]const u8) void;
extern fn Cmd_AddCommand(name: [*:0]const u8, f: Fn0) void;
extern fn Cmd_RemoveCommand(name: [*:0]const u8) void;
extern fn Cmd_Argc() c_int;
extern fn Cmd_Argv(i: c_int) [*:0]u8;
extern fn S_CodecInit() void;
extern fn S_CodecShutdown() void;
extern fn S_Base_Init(si: *SoundInterface) c_int;

// read by the mixer (snd_local.h)
export var s_volume: ?*Cvar = null;
export var s_musicVolume: ?*Cvar = null;
export var s_doppler: ?*Cvar = null;
export var s_backend: ?*Cvar = null;

var si: SoundInterface = std.mem.zeroes(SoundInterface);

/// Every function filled in.
fn validInterface(s: *const SoundInterface) bool {
    inline for (@typeInfo(SoundInterface).@"struct".field_names) |name|
        if (@field(s, name) == null) return false;
    return true;
}

pub export fn S_StartSound(origin: ?*const vec3, entnum: c_int, entchannel: c_int, sfx: c_int) void {
    if (si.StartSound) |f| f(origin, entnum, entchannel, sfx);
}

pub export fn S_StartLocalSound(sfx: c_int, channelNum: c_int) void {
    if (si.StartLocalSound) |f| f(sfx, channelNum);
}

pub export fn S_StartBackgroundTrack(intro: ?[*:0]const u8, loop: ?[*:0]const u8) void {
    if (si.StartBackgroundTrack) |f| f(intro, loop);
}

pub export fn S_StopBackgroundTrack() void {
    if (si.StopBackgroundTrack) |f| f();
}

pub export fn S_RawSamples(samples: c_int, rate: c_int, width: c_int, channels: c_int, data: ?[*]const u8, volume: f32) void {
    if (si.RawSamples) |f| f(samples, rate, width, channels, data, volume);
}

pub export fn S_StopAllSounds() void {
    if (si.StopAllSounds) |f| f();
}

pub export fn S_ClearLoopingSounds(killall: c_int) void {
    if (si.ClearLoopingSounds) |f| f(killall);
}

pub export fn S_AddLoopingSound(entityNum: c_int, origin: ?*const vec3, velocity: ?*const vec3, sfx: c_int) void {
    if (si.AddLoopingSound) |f| f(entityNum, origin, velocity, sfx);
}

pub export fn S_AddRealLoopingSound(entityNum: c_int, origin: ?*const vec3, velocity: ?*const vec3, sfx: c_int) void {
    if (si.AddRealLoopingSound) |f| f(entityNum, origin, velocity, sfx);
}

pub export fn S_StopLoopingSound(entityNum: c_int) void {
    if (si.StopLoopingSound) |f| f(entityNum);
}

pub export fn S_Respatialize(entityNum: c_int, origin: ?*const vec3, axis: ?*const [3]vec3, inwater: c_int) void {
    if (si.Respatialize) |f| f(entityNum, origin, axis, inwater);
}

pub export fn S_UpdateEntityPosition(entityNum: c_int, origin: ?*const vec3) void {
    if (si.UpdateEntityPosition) |f| f(entityNum, origin);
}

pub export fn S_Update() void {
    if (si.Update) |f| f();
}

pub export fn S_DisableSounds() void {
    if (si.DisableSounds) |f| f();
}

pub export fn S_BeginRegistration() void {
    if (si.BeginRegistration) |f| f();
}

pub export fn S_RegisterSound(sample: ?[*:0]const u8, compressed: c_int) c_int {
    return if (si.RegisterSound) |f| f(sample, compressed) else 0;
}

pub export fn S_ClearSoundBuffer() void {
    if (si.ClearSoundBuffer) |f| f();
}

pub export fn S_SoundInfo() void {
    if (si.SoundInfo) |f| f();
}

pub export fn S_SoundList() void {
    if (si.SoundList) |f| f();
}

/// play <sound> [sound] ...
fn S_Play_f() callconv(.c) void {
    const register = si.RegisterSound orelse return;
    const start = si.StartLocalSound orelse return;
    const c = Cmd_Argc();
    if (c < 2) {
        Com_Printf("Usage: play <sound filename> [sound filename] [sound filename] ...\n");
        return;
    }
    var i: c_int = 1;
    while (i < c) : (i += 1) {
        const h = register(Cmd_Argv(i), 0);
        if (h != 0) start(h, CHAN_LOCAL_SOUND);
    }
}

/// music <intro> [loop]
fn S_Music_f() callconv(.c) void {
    const start = si.StartBackgroundTrack orelse return;
    switch (Cmd_Argc()) {
        2 => start(Cmd_Argv(1), null),
        3 => start(Cmd_Argv(1), Cmd_Argv(2)),
        else => Com_Printf("music <musicfile> [loopfile]\n"),
    }
}

fn soundListCmd() callconv(.c) void {
    S_SoundList();
}
fn stopAllCmd() callconv(.c) void {
    S_StopAllSounds();
}
fn soundInfoCmd() callconv(.c) void {
    S_SoundInfo();
}

pub export fn S_Init() void {
    Com_Printf("------ Initializing Sound ------\n");

    s_volume = Cvar_Get("s_volume", "0.8", CVAR_ARCHIVE);
    s_musicVolume = Cvar_Get("s_musicvolume", "0.25", CVAR_ARCHIVE);
    s_doppler = Cvar_Get("s_doppler", "1", CVAR_ARCHIVE);
    s_backend = Cvar_Get("s_backend", "", CVAR_ROM);

    const cv = Cvar_Get("s_initsound", "1", 0);
    if (cv == null or cv.?.integer == 0) {
        Com_Printf("Sound disabled.\n");
    } else {
        S_CodecInit();

        Cmd_AddCommand("play", S_Play_f);
        Cmd_AddCommand("music", S_Music_f);
        Cmd_AddCommand("s_list", soundListCmd);
        Cmd_AddCommand("s_stop", stopAllCmd);
        Cmd_AddCommand("s_info", soundInfoCmd);

        const started = S_Base_Init(&si) != 0;
        Cvar_Set("s_backend", "base");

        if (started) {
            if (!validInterface(&si)) Com_Error(ERR_FATAL, "Sound interface invalid.");
            S_SoundInfo();
            Com_Printf("Sound initialization successful.\n");
        } else {
            Com_Printf("Sound initialization failed.\n");
        }
    }

    Com_Printf("--------------------------------\n");
}

pub export fn S_Shutdown() void {
    if (si.Shutdown) |f| f();
    si = std.mem.zeroes(SoundInterface);

    Cmd_RemoveCommand("play");
    Cmd_RemoveCommand("music");
    Cmd_RemoveCommand("s_list");
    Cmd_RemoveCommand("s_stop");
    Cmd_RemoveCommand("s_info");

    S_CodecShutdown();
}
