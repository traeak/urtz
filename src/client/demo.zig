//! Demos: Zig replacement for code/client/cl_demo.c (which was part of
//! cl_main.c).  Recording (record, stoprecord): what the server sends goes to
//! a file, after a gamestate made of what the client knows when it starts;
//! and playing one back (demo), the file's messages taking the place of the
//! server's, with timedemo's result at its end and nextdemo after it.  Only
//! Urban Terror's own format is here, .urtdemo (USE_DEMO_FORMAT_42, which
//! build.zig always sets).  The client state comes from
//! code/client/client.h, translated by build.zig.
//!
//! The same as the C, which src/client/demo_test.zig compares against
//! (code/client/cl_demo.c with these bugs fixed the same way):
//!  - demo lost its argument when there was a game or a demo to leave first:
//!    leaving tokenizes another command.  The demo played, but without a
//!    name, or wasn't found.
//!  - A message's or the header's length below zero read the rest of the
//!    file over the stack or the heap.  The header's is limited too now.
//!  - A new demo's name was written into a smaller buffer than it was told,
//!    past its end with a long player and map name; and a name cut short
//!    lost the number that makes it unique, so that looking for a free one
//!    never ended.
//!  - The name with a number wasn't cleaned: a player's or map's name with a
//!    slash in it made a folder, or left the demos'.
//!  - Recording while playing a demo took the place of the played file's
//!    handle, which ended the demo.  It's refused now.
//!  - The extension of a name shorter than one was looked for before the
//!    name's start.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");
const milliseconds = @import("syscall.zig").milliseconds;

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_sprintf(dest: [*]u8, size: c_int, fmt: [*:0]const u8, ...) void;
extern fn atoi(s: [*c]const u8) c_int;

/// The longest name a demo gets, without folder, number and extension
const max_demo_name = 200;

fn writeLong(v: c_int) void {
    const le = std.mem.nativeToLittle(c_int, v);
    _ = c.FS_Write(&le, 4, c.clc.demofile);
}

fn readLong() ?c_int {
    var v: c_int = 0;
    if (c.FS_Read(&v, 4, c.clc.demofile) != 4) return null;
    return std.mem.littleToNative(c_int, v);
}

/// A message's length and contents, then its length again, for playing
/// backwards
fn writeMessage(sequence: c_int, data: []const u8) void {
    const len: c_int = cast(c_int, data.len);
    writeLong(sequence);
    writeLong(len);
    _ = c.FS_Write(data.ptr, len, c.clc.demofile);
    writeLong(len);
}

// ---- recording ----------------------------------------------------------------

/// The message just received, without the packet's header
export fn CL_WriteDemoMessage(msg: *c.msg_t, headerBytes: c_int) void {
    writeMessage(c.clc.serverMessageSequence, msg.data[cast(usize, headerBytes)..cast(usize, msg.cursize)]);
}

export fn CL_StopRecord_f() void {
    if (c.clc.demorecording == 0) {
        Com_Printf("You are not recording a demo\n");
        return;
    }
    writeLong(-1);
    writeLong(-1);
    c.FS_FCloseFile(c.clc.demofile);
    c.clc.demofile = 0;
    c.clc.demorecording = 0;
    c.clc.spDemoRecording = 0;
    Com_Printf("Stopped recording: %s\n", &c.clc.demoName);
}

fn gametypeName(num: c_int) [*:0]const u8 {
    return switch (num) {
        c.GT_FFA => "FFA",
        c.GT_LMS => "LMS",
        c.GT_TEAM => "TDM",
        c.GT_SURVIVOR => "TS",
        c.GT_FTL => "FTL",
        c.GT_CAH => "CAH",
        c.GT_CTF => "CTF",
        c.GT_BOMB => "BOMB",
        c.GT_JUMP => "JUMP",
        c.GT_FREEZE => "FREEZE",
        else => "NA",
    };
}

fn configstring(i: usize) [*c]u8 {
    const gs = &c.cl.gameState;
    return @as([*]u8, &gs.stringData) + cast(usize, gs.stringOffsets[i]);
}

/// A name no demo has yet, of the date, player, map and gametype; and its file
fn demoFilename(name: *[c.MAX_OSPATH]u8, path: *[c.MAX_OSPATH]u8) void {
    const info = configstring(c.CS_SERVERINFO);
    const gametype = gametypeName(atoi(c.Info_ValueForKey(info, "g_gametype")));
    const mapname = c.Info_ValueForKey(info, "mapname");
    var player: [c.MAX_QPATH]u8 = undefined;
    c.Cvar_VariableStringBuffer("name", &player, player.len);
    _ = c.Q_CleanStr(&player);
    var now: c.qtime_t = undefined;
    _ = c.Com_RealTime(&now);

    var base: [c.MAX_OSPATH]u8 = undefined;
    Com_sprintf(&base, base.len, "%04d_%02d_%02d_%s_%s_%s", now.tm_year + 1900, now.tm_mon + 1, now.tm_mday, &player, mapname, gametype);
    // leave room for the folder, a number and the extension
    base[max_demo_name] = 0;
    _ = c.Q_CleanDemoStr(&base);

    c.Q_strncpyz(name, &base, name.len);
    Com_sprintf(path, path.len, "demos/%s.urtdemo", name);
    var index: c_int = 1;
    while (c.FS_FileExists(path) != 0) : (index += 1) {
        Com_sprintf(name, name.len, "%s_%d", &base, index);
        Com_sprintf(path, path.len, "demos/%s.urtdemo", name);
    }
}

/// Starts recording from here
export fn CL_Record_f() void {
    const clc = &c.clc;
    if (clc.demorecording != 0) {
        if (clc.spDemoRecording == 0) Com_Printf("You are already recording\n");
        return;
    }
    // the demo being played is in clc.demofile
    if (clc.demoplaying != 0) {
        Com_Printf("You can't record while a demo is playing\n");
        return;
    }
    if (c.cls.state != c.CA_ACTIVE) {
        Com_Printf("^3WARNING^7: you must be in a level to record\n");
        return;
    }

    var name: [c.MAX_OSPATH]u8 = undefined;
    var path: [c.MAX_OSPATH]u8 = undefined;
    demoFilename(&name, &path);
    Com_Printf("Started recording: %s...\n", &name);
    clc.demofile = c.FS_FOpenFileWrite(&path);
    if (clc.demofile == 0) {
        Com_Printf("^1ERROR^7: couldn't open %s\n", &path);
        return;
    }

    // the header: the version of the mod, of the format, and two zeros
    const modversion = std.mem.span(@as([*:0]const u8, @ptrCast(c.Info_ValueForKey(configstring(c.CS_SERVERINFO), "g_modversion"))));
    writeLong(cast(c_int, modversion.len));
    _ = c.FS_Write(modversion.ptr, cast(c_int, modversion.len), clc.demofile);
    writeLong(c.DEMO_VERSION);
    writeLong(0);
    writeLong(0);

    clc.demorecording = 1;
    clc.spDemoRecording = @intFromBool(c.Cvar_VariableValue("ui_recordSPDemo") != 0);
    c.Q_strncpyz(&clc.demoName, &name, clc.demoName.len);
    // nothing is saved until a message comes that isn't delta compressed
    clc.demowaiting = 1;

    var data: [c.MAX_MSGLEN]u8 = undefined;
    const buf = gamestate(&data);
    writeMessage(clc.serverMessageSequence -% 1, data[0..cast(usize, buf.cursize)]);
}

/// The gamestate, as the server would send it now
fn gamestate(data: *[c.MAX_MSGLEN]u8) c.msg_t {
    var buf: c.msg_t = undefined;
    c.MSG_Init(&buf, data, data.len);
    c.MSG_Bitstream(&buf);
    // all messages from a server acknowledge a command
    c.MSG_WriteLong(&buf, c.clc.reliableSequence);
    c.MSG_WriteByte(&buf, c.svc_gamestate);
    c.MSG_WriteLong(&buf, c.clc.serverCommandSequence);
    for (c.cl.gameState.stringOffsets, 0..) |offset, i| {
        if (offset == 0) continue;
        c.MSG_WriteByte(&buf, c.svc_configstring);
        c.MSG_WriteShort(&buf, cast(c_int, i));
        c.MSG_WriteBigString(&buf, configstring(i));
    }
    var nullstate = std.mem.zeroes(c.entityState_t);
    for (&c.cl.entityBaselines) |*ent| {
        if (ent.number == 0) continue;
        c.MSG_WriteByte(&buf, c.svc_baseline);
        c.MSG_WriteDeltaEntity(&buf, &nullstate, ent, c.qtrue);
    }
    c.MSG_WriteByte(&buf, c.svc_EOF);
    c.MSG_WriteLong(&buf, c.clc.clientNum);
    c.MSG_WriteLong(&buf, c.clc.checksumFeed);
    c.MSG_WriteByte(&buf, c.svc_EOF);
    return buf;
}

// ---- playing ------------------------------------------------------------------

/// Whether a demo is played as fast as it goes
export fn CL_TimingDemo() c.qboolean {
    return @intFromBool(c.clc.demoplaying != 0 and c.cl_timedemo != null and c.cl_timedemo.*.integer != 0);
}

/// The end of a demo, also of one that's broken.  It clears clc, and may
/// start the next demo.
fn demoCompleted() void {
    if (c.cl_timedemo != null and c.cl_timedemo.*.integer != 0) {
        const t = milliseconds() -% c.clc.timeDemoStart;
        if (0 < t) {
            const frames = c.clc.timeDemoFrames;
            Com_Printf("%i frames, %3.1f seconds: %3.1f fps\n", frames, cast(f64, t) / 1000.0, cast(f64, frames) * 1000.0 / cast(f64, t));
        }
    }
    c.CL_Disconnect(c.qtrue);
    CL_NextDemo();
}

/// The next message of the demo, as if it came from the server
export fn CL_ReadDemoMessage() void {
    var data: [c.MAX_MSGLEN]u8 = undefined;
    var buf = readMessage(&data) orelse return demoCompleted();
    c.clc.lastPacketTime = c.cls.realtime;
    c.CL_ParseServerMessage(&buf);
}

/// Null at the demo's end
fn readMessage(data: *[c.MAX_MSGLEN]u8) ?c.msg_t {
    if (c.clc.demofile == 0) return null;
    c.clc.serverMessageSequence = readLong() orelse return null;
    var buf: c.msg_t = undefined;
    c.MSG_Init(&buf, data, data.len);
    buf.cursize = readLong() orelse return null;
    if (buf.cursize <= 0) return null; // -1 is the end
    if (buf.maxsize < buf.cursize) Com_Error(c.ERR_DROP, "CL_ReadDemoMessage: demoMsglen > MAX_MSGLEN");
    if (c.FS_Read(data, buf.cursize, c.clc.demofile) != buf.cursize) {
        Com_Printf("^3WARNING^7: demo file was truncated\n");
        return null;
    }
    if ((readLong() orelse return null) != buf.cursize) return null;
    return buf;
}

/// demo <name>
export fn CL_PlayDemo_f() void {
    if (c.Cmd_Argc() != 2) {
        Com_Printf("Usage: demo <demoname>\n");
        return;
    }
    // disconnecting tokenizes another command
    var arg: [c.MAX_OSPATH]u8 = undefined;
    c.Q_strncpyz(&arg, c.Cmd_Argv(1), arg.len);

    // make sure a local server is killed
    // 2 means don't force disconnect of local client
    c.Cvar_Set("sv_killserver", "2");
    c.CL_Disconnect(c.qtrue);

    var path: [c.MAX_OSPATH]u8 = undefined;
    const given = std.mem.sliceTo(&arg, 0);
    if (std.mem.endsWith(u8, given, ".urtdemo") or std.mem.endsWith(u8, given, ".URTDEMO")) {
        Com_sprintf(&path, path.len, "demos/%s", &arg);
        _ = c.FS_FOpenFileRead(&path, &c.clc.demofile, c.qtrue);
    } else {
        Com_sprintf(&path, path.len, "demos/%s.urtdemo", &arg);
        _ = c.FS_FOpenFileRead(&path, &c.clc.demofile, c.qtrue);
        Com_Printf(if (c.clc.demofile != 0) "Demo file: %s\n" else "Not found: %s\n", &path);
    }
    if (c.clc.demofile == 0) Com_Error(c.ERR_DROP, "couldn't open %s", &path);
    c.Q_strncpyz(&c.clc.demoName, &arg, c.clc.demoName.len);
    c.Con_Close();
    if (!readHeader()) return demoCompleted();

    c.cls.state = c.CA_CONNECTED;
    c.clc.demoplaying = 1;
    c.Q_strncpyz(&c.cls.servername, &arg, c.cls.servername.len);

    // read demo messages until connected
    while (c.CA_CONNECTED <= c.cls.state and c.cls.state < c.CA_PRIMED) CL_ReadDemoMessage();

    // don't get the first snapshot this frame, to prevent the long
    // time from the gamestate load from messing causing a time skip
    c.clc.firstDemoFrameSkipped = 0;
}

/// Whether it's a demo of the format played here
fn readHeader() bool {
    // the version of the mod it was recorded with
    const len = readLong() orelse return false;
    var modversion: [c.BIG_INFO_STRING]u8 = undefined;
    if (len < 0 or modversion.len < len) return false;
    if (c.FS_Read(&modversion, len, c.clc.demofile) != len) return false;

    const version = readLong() orelse return false;
    if (version != c.DEMO_VERSION) {
        Com_Printf("^1ERROR^7: protocol %d not supported for demo playback\n", version);
        return false;
    }
    for (0..2) |_| {
        if ((readLong() orelse return false) != 0) return false;
    }
    return true;
}

/// Closing the main menu starts the demo loop again
export fn CL_StartDemoLoop() void {
    c.Cbuf_AddText("d1\n");
    c.cls.keyCatchers = 0;
}

/// When a demo or cinematic ends: runs the command in the cvar nextdemo
export fn CL_NextDemo() void {
    var v: [c.MAX_STRING_CHARS]u8 = undefined;
    c.Q_strncpyz(&v, c.Cvar_VariableString("nextdemo"), v.len);
    Com_DPrintf("CL_NextDemo: %s\n", &v);
    if (v[0] == 0) return;
    c.Cvar_Set("nextdemo", "");
    c.Cbuf_AddText(&v);
    c.Cbuf_AddText("\n");
    c.Cbuf_Execute();
}
