//! Server message parsing and the client's netchan wrapper: Zig replacement
//! for code/client/cl_parse.c and code/client/cl_net_chan.c.  Reads what the
//! server (or a demo) sends: gamestates (configstrings and entity
//! baselines), snapshots (player state and delta-compressed entities),
//! server commands and download blocks; and XORs the client's packets as
//! protocol 68 does (CL_Netchan_Transmit / CL_Netchan_Process).
//!
//! The client state (cl, clc, cls) is used as it is laid out in C, through
//! code/client/client.h translated by build.zig (src/c/client.h).  The
//! message reading is the engine's MSG_* (src/net/msg_c.zig).
//!
//! The same as the C, which src/client/parse_test.zig compares against
//! (code/client/cl_parse.c and cl_net_chan.c with the bugs below fixed the
//! same way), apart from these.  In both:
//! - The compressed pure list: TextDecode6Bit terminates the names it
//!   decodes (the C wrote its "overflow" terminator into the encoded input
//!   instead, up to 32 KB past a 16 KB buffer, and left the names
//!   unterminated when they filled the buffer or the input ended without a
//!   terminator, so they ran on into whatever the last server sent); the
//!   checksum count has to fit in what was received (the C read past the
//!   data, two bytes past the buffer at the most), and the 7-bit decoding
//!   stops at the end of its buffer (the gamestate's size keeps it there,
//!   but nothing checked).
//! - cl_shownet 2 and an unreadable command byte (-1) print "BAD CMD" (the
//!   C read svc_strings[-1]).
//! - Clearing the snapshots between the last one and a new one stops after
//!   all 32 are cleared (the C could count through 4 billion message
//!   numbers when a demo's numbers jumped back across the int range).
//! - The server's download error goes to Com_Error as an argument, not as
//!   the format (the same text: MSG_ReadString turns '%' into '.').
//! Not in the reference:
//! - newsize (the sum of the sizes of the messages received) is gone:
//!   nothing read it.
//! - A snapshot's entity number can decode to 1024..1027 (the Huffman
//!   code's NYT symbol is 256): MSG_ReadDeltaEntity refuses it, as before,
//!   but the base it is given is a real one (the C pointed past
//!   entityBaselines, unread).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
const Com_Printf = c.Com_Printf;
const Com_DPrintf = c.Com_DPrintf;

const ERR_DROP = c.ERR_DROP;
const max_parse_entities: usize = cast(usize, c.MAX_PARSE_ENTITIES);
const max_gentities: c_int = c.MAX_GENTITIES;
const packet_backup: c_int = c.PACKET_BACKUP;
const max_reliable: usize = cast(usize, c.MAX_RELIABLE_COMMANDS);
const none_yet: c_int = 99999;

/// Read by cl_cgame.c, cl_ui.c and cl_main.c.
export var cl_connectedToPureServer: c_int = 0;
export var cl_connectedToCheatServer: c_int = 0;

const svc_strings = [_][*:0]const u8{
    "svc_bad",
    "svc_nop",
    "svc_gamestate",
    "svc_configstring",
    "svc_baseline",
    "svc_serverCommand",
    "svc_download",
    "svc_snapshot",
};

fn shownet() c_int {
    return c.cl_shownet.*.integer;
}

fn showNet(msg: *c.msg_t, s: [*:0]const u8) void {
    if (2 <= shownet()) Com_Printf("%3i:%s\n", msg.readcount - 1, s);
}

/// x & mask for an int that may be negative, as C's two's complement &.
fn wrap(x: c_int, n: usize) usize {
    return @as(u32, @bitCast(x)) & cast(u32, n - 1);
}

fn parseEntity(i: c_int) *c.entityState_t {
    return &c.cl.parseEntities[wrap(i, max_parse_entities)];
}

// ---------------------------------------------------------------------------
// Snapshots

/// CL_DeltaEntity: parses one entity of a snapshot from `old` (or copies it
/// unchanged) into the circular parseEntities buffer.
fn deltaEntity(msg: *c.msg_t, frame: *c.clSnapshot_t, newnum: c_int, old: *c.entityState_t, unchanged: bool) void {
    const state = parseEntity(c.cl.parseEntitiesNum);
    if (unchanged) {
        state.* = old.*;
    } else {
        c.MSG_ReadDeltaEntity(msg, old, state, newnum);
    }
    if (state.number == max_gentities - 1) return; // delta removed
    c.cl.parseEntitiesNum +%= 1;
    frame.numEntities +%= 1;
}

const OldFrame = struct {
    frame: ?*c.clSnapshot_t,
    index: c_int = 0,
    state: ?*c.entityState_t = null,
    num: c_int = none_yet,

    fn load(o: *OldFrame) void {
        const f = o.frame orelse return;
        if (f.numEntities <= o.index) {
            o.num = none_yet;
        } else {
            o.state = parseEntity(f.parseEntitiesNum +% o.index);
            o.num = o.state.?.number;
        }
    }

    fn next(o: *OldFrame) void {
        o.index += 1;
        o.load();
    }
};

/// CL_ParsePacketEntities
fn parsePacketEntities(msg: *c.msg_t, oldframe: ?*c.clSnapshot_t, newframe: *c.clSnapshot_t) void {
    newframe.parseEntitiesNum = c.cl.parseEntitiesNum;
    newframe.numEntities = 0;

    var old: OldFrame = .{ .frame = oldframe };
    old.load();

    while (true) {
        const newnum = c.MSG_ReadBits(msg, c.GENTITYNUM_BITS);
        if (newnum == max_gentities - 1) break;
        if (msg.cursize < msg.readcount) Com_Error(ERR_DROP, "CL_ParsePacketEntities: end of message");

        while (old.num < newnum) {
            // one or more entities from the old packet are unchanged
            if (shownet() == 3) Com_Printf("%3i:  unchanged: %i\n", msg.readcount, old.num);
            deltaEntity(msg, newframe, old.num, old.state.?, true);
            old.next();
        }
        if (old.num == newnum) {
            // delta from the previous state
            if (shownet() == 3) Com_Printf("%3i:  delta: %i\n", msg.readcount, newnum);
            deltaEntity(msg, newframe, newnum, old.state.?, false);
            old.next();
            continue;
        }
        if (newnum < old.num) {
            // delta from the baseline
            if (shownet() == 3) Com_Printf("%3i:  baseline: %i\n", msg.readcount, newnum);
            // the Huffman code can give 1024..1027 (the NYT symbol is 256);
            // MSG_ReadDeltaEntity refuses those before reading the base
            const base = if (newnum < max_gentities) &c.cl.entityBaselines[cast(usize, newnum)] else &c.cl.entityBaselines[0];
            deltaEntity(msg, newframe, newnum, base, false);
            continue;
        }
    }

    // any remaining entities in the old frame are copied over
    while (old.num != none_yet) {
        if (shownet() == 3) Com_Printf("%3i:  unchanged: %i\n", msg.readcount, old.num);
        deltaEntity(msg, newframe, old.num, old.state.?, true);
        old.next();
    }
}

/// CL_ParseSnapshot: a valid snapshot becomes cl.snap and is kept in
/// cl.snapshots; an invalid one is read and dropped.
fn parseSnapshot(msg: *c.msg_t) void {
    var new = std.mem.zeroes(c.clSnapshot_t);

    // any server commands in this message came before the snapshot
    new.serverCommandNum = c.clc.serverCommandSequence;
    new.serverTime = c.MSG_ReadLong(msg);

    // if we were just unpaused, only now can the change take effect
    c.cl_paused.*.modified = 0;

    new.messageNum = c.clc.serverMessageSequence;
    const delta_num = c.MSG_ReadByte(msg);
    new.deltaNum = if (delta_num == 0) -1 else new.messageNum -% delta_num;
    new.snapFlags = c.MSG_ReadByte(msg);

    // a delta from a frame we no longer have is read, but not used
    var old: ?*c.clSnapshot_t = null;
    if (new.deltaNum <= 0) {
        new.valid = 1; // uncompressed frame
        c.clc.demowaiting = 0; // recording can start now
    } else {
        const o = &c.cl.snapshots[wrap(new.deltaNum, cast(usize, packet_backup))];
        old = o;
        if (o.valid == 0) {
            Com_Printf("Delta from invalid frame (not supposed to happen!).\n");
        } else if (o.messageNum != new.deltaNum) {
            Com_Printf("Delta frame too old.\n");
        } else if (c.MAX_PARSE_ENTITIES - 128 < c.cl.parseEntitiesNum -% o.parseEntitiesNum) {
            Com_Printf("Delta parseEntitiesNum too old.\n");
        } else {
            new.valid = 1;
        }
    }

    const len = c.MSG_ReadByte(msg);
    if (len < 0 or new.areamask.len < len) Com_Error(ERR_DROP, "CL_ParseSnapshot: Invalid size %d for areamask.", len);
    c.MSG_ReadData(msg, &new.areamask, len);

    showNet(msg, "playerstate");
    c.MSG_ReadDeltaPlayerstate(msg, if (old) |o| &o.ps else null, &new.ps);

    showNet(msg, "packet entities");
    parsePacketEntities(msg, old, &new);

    if (new.valid == 0) return;

    // clear the valid flags of the snapshots between the last one and this
    // one, so a dropped packet doesn't look valid to delta from later
    var old_num = c.cl.snap.messageNum +% 1;
    if (packet_backup <= new.messageNum -% old_num) old_num = new.messageNum -% (packet_backup - 1);
    if (old_num < new.messageNum) {
        const n: u32 = @bitCast(new.messageNum -% old_num);
        var k: u32 = 0;
        while (k < @min(n, cast(u32, packet_backup))) : (k += 1) {
            c.cl.snapshots[wrap(old_num +% @as(c_int, @bitCast(k)), cast(usize, packet_backup))].valid = 0;
        }
    }

    c.cl.snap = new;
    c.cl.snap.ping = 999;
    // ping: the time since the oldest packet the server had seen
    var i: c_int = 0;
    while (i < packet_backup) : (i += 1) {
        const p = &c.cl.outPackets[wrap(c.clc.netchan.outgoingSequence -% 1 -% i, cast(usize, packet_backup))];
        if (p.p_serverTime <= c.cl.snap.ps.commandTime) {
            c.cl.snap.ping = c.cls.realtime -% p.p_realtime;
            break;
        }
    }
    // kept for later deltas
    c.cl.snapshots[wrap(c.cl.snap.messageNum, cast(usize, packet_backup))] = c.cl.snap;

    if (shownet() == 3) Com_Printf("   snapshot:%i  delta:%i  ping:%i\n", c.cl.snap.messageNum, c.cl.snap.deltaNum, c.cl.snap.ping);

    c.cl.newSnapshots = 1;
    if (!@import("builtin").is_test) @import("graph.zig").update(&c.cl.snap);
}

// ---------------------------------------------------------------------------
// The compressed pure list

const val2char = "\x00 !#%&'()+,-.0123456789;=@[]^_\x60abcdefghijklmnopqrstuvwxyz{}~";

/// TextDecode6Bit: the pk3 names of the compressed pure list, 6 bits a
/// character, with four codes for common pieces of names.  `out` is
/// always terminated.
fn textDecode6Bit(in: []const u8, out: []u8) void {
    const olen: i32 = cast(i32, out.len);
    var op: i32 = -1; // the encoder added a space at the start
    const pieces = [4][]const u8{ " ut4_", " ut_", "_beta", "jumps" };
    for (in) |b| {
        if (64 <= b) Com_Error(ERR_DROP, "TextDecode6Bit: Character value out of range (%d)\n", @as(c_int, b));
        if (b < 60) {
            const v = val2char[b];
            if (0 <= op) out[cast(usize, op)] = v;
            op += 1;
            if (v == 0) {
                if (op <= 0) out[0] = 0;
                return;
            }
        } else {
            const piece = pieces[b - 60];
            const n: i32 = cast(i32, piece.len);
            if (olen < op + n) {
                out[cast(usize, @max(op, 0))] = 0;
                Com_Printf("TextDecode6Bit: target buffer overflow!\n");
                return;
            }
            for (piece, 0..) |ch, k| {
                const at = op + cast(i32, k);
                if (0 <= at) out[cast(usize, at)] = ch;
            }
            op += n;
        }
        if (op == olen) break;
    }
    out[cast(usize, std.math.clamp(op, 0, olen - 1))] = 0;
}

var pure_buf: [cast(usize, c.PURE_COMPRESS_BUFFER)]u8 = @splat(0);
var pure_sums: [16384]u8 = @splat(0);
var pure_names: [c.BIG_INFO_STRING * 4]u8 = @splat(0);

/// CL_ParseCompressedPureList: the pure list from the last
/// PURE_COMPRESS_NUMCS configstrings (7-bit text with '@' escapes, holding
/// a count, the checksums and the Huffman-coded names).
fn parseCompressedPureList() void {
    const buf = &pure_buf;
    // 7-bit text to bytes
    var esc = false;
    var shc: u5 = 0;
    var sh: u32 = 0;
    var bl: usize = 0;
    var i: c_int = 0;
    while (i < c.PURE_COMPRESS_NUMCS and bl < buf.len) : (i += 1) {
        const off = c.cl.gameState.stringOffsets[cast(usize, c.MAX_CONFIGSTRINGS - c.PURE_COMPRESS_NUMCS + i)];
        var s: [*:0]const u8 = @ptrCast(&c.cl.gameState.stringData[cast(usize, off)]);
        while (s[0] != 0 and bl < buf.len) {
            var v: u32 = s[0];
            s += 1;
            if (esc) {
                v -%= 1;
                esc = false;
            } else if (v == '@') {
                esc = true;
                continue;
            }
            sh = (sh << 7) | v;
            shc += 7;
            if (8 <= shc) {
                shc -= 8;
                buf[bl] = @truncate(sh >> shc);
                bl += 1;
            }
        }
    }

    Com_Printf("Pure filelist compressed size: %d\n", cast(c_int, bl));
    if (bl < 2 + 4 + 1) Com_Error(ERR_DROP, "CL_ParseCompressedPureList: CS data too short to be valid (%d bytes)\n", cast(c_int, bl));

    // Huffman-coded names after the checksums
    var msg = std.mem.zeroes(c.msg_t);
    msg.maxsize = buf.len;
    msg.cursize = cast(c_int, bl);
    msg.data = buf;
    const l: usize = (@as(usize, buf[0]) | @as(usize, buf[1]) << 8) * 4;
    if (bl < 2 + l or l < 4) Com_Error(ERR_DROP, "Malformed compressed pure filelist size");
    c.Huff_Decompress(&msg, cast(c_int, 2 + l));

    Com_Printf("Pure filelist (%d files) decompressed size: %d\n", cast(c_int, l / 4), cast(c_int, bl));

    // the checksums as text
    var n: usize = 0;
    pure_sums[0] = 0;
    var k: usize = 0;
    while (k < l) : (k += 4) {
        const chs = std.mem.readInt(i32, buf[2 + k ..][0..4], .little);
        var tmp: [16]u8 = undefined;
        const t = std.fmt.bufPrint(&tmp, "{d} ", .{chs}) catch unreachable;
        if (pure_sums.len <= n + t.len + 1) Com_Error(ERR_DROP, "Checksum buffer overflow");
        @memcpy(pure_sums[n..][0..t.len], t);
        n += t.len;
        pure_sums[n] = 0;
    }
    if (n != 0 and pure_sums[n - 1] == ' ') pure_sums[n - 1] = 0; // the last space

    const names_at = 2 + l;
    const names_len: usize = if (names_at < cast(usize, msg.cursize)) cast(usize, msg.cursize) - names_at else 0;
    textDecode6Bit(buf[names_at..][0..names_len], &pure_names);

    // as many names as checksums, or near enough
    const names = std.mem.sliceTo(&pure_names, 0);
    const fnames: c_int = cast(c_int, 1 + std.mem.count(u8, names, " "));
    const sums: c_int = cast(c_int, l / 4);
    Com_DPrintf("FNAMES: %d  CHSUMS: %d\n", fnames, sums);
    if (2 < @abs(fnames - sums)) Com_Printf("WARNING: Compressed purelist inconsistency!! (FN:%d/CH:%d)\n", fnames, sums);

    if (c.com_developer.*.value != 0) {
        // too long for the console
        std.debug.print("FNAMES: \"{s}\"\nCHSUMS: \"{s}\"\n", .{ names, std.mem.sliceTo(&pure_sums, 0) });
    }
    c.FS_PureServerSetLoadedPaks(&pure_sums, &pure_names);
}

// ---------------------------------------------------------------------------
// Gamestate

fn configString(i: c_int) [*:0]const u8 {
    return @ptrCast(&c.cl.gameState.stringData[cast(usize, c.cl.gameState.stringOffsets[cast(usize, i)])]);
}

/// CL_SystemInfoChanged: the systeminfo configstring changed (at every
/// gamestate, and from cgame's configstring updates): take the server id,
/// the pure lists and the server's cvars from it.
export fn CL_SystemInfoChanged() void {
    const info = configString(c.CS_SYSTEMINFO);
    // further messages to the server carry the new id
    c.cl.serverId = c.atoi(c.Info_ValueForKey(info, "sv_serverid"));

    if (c.clc.demoplaying != 0) return; // no cvars from demos

    cl_connectedToCheatServer = c.atoi(c.Info_ValueForKey(info, "sv_cheats"));
    if (cl_connectedToCheatServer == 0) c.Cvar_SetCheatState();

    // the pure server lists
    var s: [*c]const u8 = c.Info_ValueForKey(info, "sv_paks");
    var t: [*c]const u8 = c.Info_ValueForKey(info, "sv_pakNames");
    if (s[0] == '*' and s[1] == 0 and t[0] == '*' and t[1] == 0) {
        Com_Printf("Using compressed pure file list\n");
        parseCompressedPureList();
    } else {
        Com_Printf("Using standard pure file list\n");
        c.FS_PureServerSetLoadedPaks(s, t);
    }
    s = c.Info_ValueForKey(info, "sv_referencedPaks");
    t = c.Info_ValueForKey(info, "sv_referencedPakNames");
    c.FS_PureServerSetReferencedPaks(s, t);

    // the server's cvars
    var key: [c.BIG_INFO_KEY]u8 = undefined;
    var value: [c.BIG_INFO_VALUE]u8 = undefined;
    var game_set = false;
    var p: [*c]const u8 = info;
    while (p != null) {
        c.Info_NextPair(&p, &key, &value);
        if (key[0] == 0) break;
        if (c.Q_stricmp(&key, "fs_game") == 0) {
            if (c.FS_CheckDirTraversal(&value) != 0) {
                Com_Printf(c.S_COLOR_YELLOW ++ "WARNING: Server sent invalid fs_game value %s\n", &value);
                continue;
            }
            game_set = true;
        }
        const flags = c.Cvar_Flags(&key);
        if (flags == -1) { // CVAR_NONEXISTENT
            _ = c.Cvar_Get(&key, &value, c.CVAR_SERVER_CREATED | c.CVAR_ROM);
        } else {
            // a cvar the server may not set keeps its value
            if (flags & (c.CVAR_SYSTEMINFO | c.CVAR_SERVER_CREATED) == 0) {
                Com_Printf(c.S_COLOR_YELLOW ++ "WARNING: server is not allowed to set %s=%s\n", &key, &value);
                continue;
            }
            c.Cvar_Set(&key, &value);
        }
    }
    // no game from the server: none here either
    if (!game_set and c.Cvar_VariableString("fs_game")[0] != 0) c.Cvar_Set("fs_game", "");
    cl_connectedToPureServer = toInt(c.Cvar_VariableValue("sv_pure"));
}

/// float to int as x86-64 converts (out of range: INT_MIN).
fn toInt(f: f32) c_int {
    if (f != f or !(-2147483648.0 <= f and f < 2147483648.0)) return std.math.minInt(c_int);
    return cast(c_int, f);
}

/// CL_ParseServerInfo
fn parseServerInfo() void {
    const info = configString(c.CS_SERVERINFO);
    c.clc.g_gametype = c.atoi(c.Info_ValueForKey(info, "g_gametype"));
    c.clc.g_walljumps = c.atoi(c.Info_ValueForKey(info, "g_walljumps"));
    c.clc.sv_allowDownload = c.atoi(c.Info_ValueForKey(info, "sv_allowDownload"));
    c.Q_strncpyz(&c.clc.sv_dlURL, c.Info_ValueForKey(info, "sv_dlURL"), cast(c_int, c.clc.sv_dlURL.len));
    c.Q_strncpyz(&c.clc.mapname, c.Info_ValueForKey(info, "mapname"), cast(c_int, c.clc.mapname.len));
}

/// CL_ParseGamestate: a new level (or a reconnect): the configstrings and
/// entity baselines.
fn parseGamestate(msg: *c.msg_t) void {
    c.Con_Close();
    c.clc.connectPacketCount = 0;
    c.CL_ClearState(); // wipe the local client state

    // a gamestate always marks a server command sequence
    c.clc.serverCommandSequence = c.MSG_ReadLong(msg);

    const gs = &c.cl.gameState;
    gs.dataCount = 1; // a 0 at the start for configstrings never set
    while (true) {
        const cmd = c.MSG_ReadByte(msg);
        if (cmd == c.svc_EOF) break;
        if (cmd == c.svc_configstring) {
            const i = c.MSG_ReadShort(msg);
            if (i < 0 or c.MAX_CONFIGSTRINGS <= i) Com_Error(ERR_DROP, "configstring > MAX_CONFIGSTRINGS");
            const s = std.mem.span(c.MSG_ReadBigString(msg));
            const len: c_int = cast(c_int, s.len);
            if (c.MAX_GAMESTATE_CHARS < len + 1 + gs.dataCount) Com_Error(ERR_DROP, "MAX_GAMESTATE_CHARS exceeded");
            gs.stringOffsets[cast(usize, i)] = gs.dataCount;
            @memcpy(gs.stringData[cast(usize, gs.dataCount)..][0 .. s.len + 1], s.ptr[0 .. s.len + 1]);
            gs.dataCount += len + 1;
        } else if (cmd == c.svc_baseline) {
            const newnum = c.MSG_ReadBits(msg, c.GENTITYNUM_BITS);
            if (newnum < 0 or max_gentities <= newnum) Com_Error(ERR_DROP, "Baseline number out of range: %i", newnum);
            var nullstate = std.mem.zeroes(c.entityState_t);
            c.MSG_ReadDeltaEntity(msg, &nullstate, &c.cl.entityBaselines[cast(usize, newnum)], newnum);
        } else {
            Com_Error(ERR_DROP, "CL_ParseGamestate: bad command byte");
        }
    }

    c.clc.clientNum = c.MSG_ReadLong(msg);
    c.clc.checksumFeed = c.MSG_ReadLong(msg);

    parseServerInfo();
    CL_SystemInfoChanged(); // the server id and the server's cvars

    // stop recording now, so the demo doesn't end with a level load
    if (c.cl_autoRecordDemo.*.integer != 0 and c.clc.demorecording != 0) c.CL_StopRecord_f();

    // a new game directory restarts the filesystem
    _ = c.FS_ConditionalRestart(c.clc.checksumFeed);

    // downloads come before cgame starts
    c.CL_InitDownloads();

    // make sure the game starts
    c.Cvar_Set("cl_paused", "0");
}

// ---------------------------------------------------------------------------
// Downloads and server commands

/// CL_ParseDownload: one block of the file being downloaded.
fn parseDownload(msg: *c.msg_t) void {
    if (c.clc.downloadTempName[0] == 0) {
        Com_Printf("Server sending download, but no download was requested\n");
        c.CL_AddReliableCommand("stopdl");
        return;
    }

    const block: u16 = @truncate(@as(u32, @bitCast(c.MSG_ReadShort(msg))));
    if (block == 0 and c.clc.downloadBlock == 0) {
        // block zero also holds the file size
        c.clc.downloadSize = c.MSG_ReadLong(msg);
        c.Cvar_SetValue("cl_downloadSize", cast(f32, c.clc.downloadSize));
        if (c.clc.downloadSize < 0) Com_Error(ERR_DROP, "%s", c.MSG_ReadString(msg));
    }

    var data: [c.MAX_MSGLEN]u8 = undefined;
    const size = c.MSG_ReadShort(msg);
    if (size < 0 or data.len < size) Com_Error(ERR_DROP, "CL_ParseDownload: Invalid size %d for download chunk.", size);
    c.MSG_ReadData(msg, &data, size);

    if (c.clc.downloadBlock & 0xFFFF != block) {
        Com_DPrintf("CL_ParseDownload: Expected block %d, got %d\n", c.clc.downloadBlock & 0xFFFF, @as(c_int, block));
        return;
    }

    // open the file at the first block
    if (c.clc.download == 0) {
        c.clc.download = c.FS_SV_FOpenFileWrite(&c.clc.downloadTempName);
        if (c.clc.download == 0) {
            Com_Printf("Could not create %s\n", &c.clc.downloadTempName);
            c.CL_AddReliableCommand("stopdl");
            c.CL_NextDownload();
            return;
        }
    }

    if (size != 0) _ = c.FS_Write(&data, size, c.clc.download);

    var cmd: [32]u8 = undefined;
    c.CL_AddReliableCommand((std.fmt.bufPrintSentinel(&cmd, "nextdl {d}", .{c.clc.downloadBlock}, 0) catch unreachable).ptr);
    c.clc.downloadBlock +%= 1;
    c.clc.downloadCount +%= size;
    c.Cvar_SetValue("cl_downloadCount", cast(f32, c.clc.downloadCount)); // for the UI

    if (size == 0) { // a block of 0 bytes ends the file
        if (c.clc.download != 0) {
            c.FS_FCloseFile(c.clc.download);
            c.clc.download = 0;
            c.FS_SV_Rename(&c.clc.downloadTempName, &c.clc.downloadName);
        }
        c.clc.downloadTempName[0] = 0;
        c.clc.downloadName[0] = 0;
        c.Cvar_Set("cl_downloadName", "");

        // acknowledge now (twice, to make sure), or the server keeps
        // sending the last block while the level loads
        c.CL_WritePacket();
        c.CL_WritePacket();

        c.CL_NextDownload(); // the next file, if any
    }
}

/// CL_ParseCommandString: kept until cgame asks for it.
fn parseCommandString(msg: *c.msg_t) void {
    const seq = c.MSG_ReadLong(msg);
    const s = c.MSG_ReadString(msg);
    if (seq <= c.clc.serverCommandSequence) return; // already have it
    c.clc.serverCommandSequence = seq;
    const cmd = &c.clc.serverCommands[wrap(seq, max_reliable)];
    c.Q_strncpyz(cmd, s, cast(c_int, cmd.len));
}

/// CL_ParseServerMessage
export fn CL_ParseServerMessage(msg: *c.msg_t) void {
    if (shownet() == 1) {
        Com_Printf("%i ", msg.cursize);
    } else if (2 <= shownet()) {
        Com_Printf("------------------\n");
    }

    c.MSG_Bitstream(msg);

    // the reliable sequence acknowledge number
    c.clc.reliableAcknowledge = c.MSG_ReadLong(msg);
    if (c.clc.reliableAcknowledge < c.clc.reliableSequence -% c.MAX_RELIABLE_COMMANDS) {
        c.clc.reliableAcknowledge = c.clc.reliableSequence;
    }

    while (true) {
        if (msg.cursize < msg.readcount) Com_Error(ERR_DROP, "CL_ParseServerMessage: read past end of server message");

        const cmd = c.MSG_ReadByte(msg);
        if (cmd == c.svc_EOF) {
            showNet(msg, "END OF MESSAGE");
            break;
        }
        if (2 <= shownet()) {
            if (0 <= cmd and cmd < svc_strings.len) {
                showNet(msg, svc_strings[cast(usize, cmd)]);
            } else {
                Com_Printf("%3i:BAD CMD %i\n", msg.readcount - 1, cmd);
            }
        }

        switch (cmd) {
            c.svc_nop => {},
            c.svc_serverCommand => parseCommandString(msg),
            c.svc_gamestate => parseGamestate(msg),
            c.svc_snapshot => parseSnapshot(msg),
            c.svc_download => parseDownload(msg),
            else => Com_Error(ERR_DROP, "CL_ParseServerMessage: illegible server message\n"),
        }
    }
}

// ---------------------------------------------------------------------------
// Netchan (cl_net_chan.c)

/// The XOR key walk shared by encode and decode: the key changes with each
/// byte of `s` (a command string, started over at its end).
fn xorWith(data: [*]u8, from: usize, to: usize, key0: u8, s: *const [c.MAX_STRING_CHARS]u8) void {
    var key = key0;
    var index: usize = 0;
    var i = from;
    while (i < to) : (i += 1) {
        if (s[index] == 0) index = 0;
        const ch: u8 = if (127 < s[index] or s[index] == '%') '.' else s[index];
        key ^= @truncate(@as(u32, ch) << @intCast(i & 1));
        index += 1;
        data[i] ^= key;
    }
}

/// CL_Netchan_Encode: the first 12 bytes (server id, message and reliable
/// acknowledges) stay as they are; the rest is XORed with a key from the
/// challenge, those and the last server command acknowledged.
fn encode(msg: *c.msg_t) void {
    if (msg.cursize <= c.CL_ENCODE_START) return;

    const readcount = msg.readcount;
    const bit = msg.bit;
    const oob = msg.oob;
    msg.bit = 0;
    msg.readcount = 0;
    msg.oob = 0;
    const server_id = c.MSG_ReadLong(msg);
    const message_ack = c.MSG_ReadLong(msg);
    const reliable_ack = c.MSG_ReadLong(msg);
    msg.oob = oob;
    msg.bit = bit;
    msg.readcount = readcount;

    const s = &c.clc.serverCommands[wrap(reliable_ack, max_reliable)];
    const key: u8 = @truncate(@as(u32, @bitCast(c.clc.challenge ^ server_id ^ message_ack)));
    xorWith(msg.data, cast(usize, c.CL_ENCODE_START), cast(usize, msg.cursize), key, s);
}

/// CL_Netchan_Decode: the server's packets, keyed by the challenge, the
/// netchan sequence and the client command the packet acknowledges.
fn decode(msg: *c.msg_t) void {
    const readcount = msg.readcount;
    const bit = msg.bit;
    const oob = msg.oob;
    msg.oob = 0;
    const reliable_ack = c.MSG_ReadLong(msg);
    msg.oob = oob;
    msg.bit = bit;
    msg.readcount = readcount;

    const s = &c.clc.reliableCommands[wrap(reliable_ack, max_reliable)];
    const seq = std.mem.readInt(u32, msg.data[0..4], .little);
    const key: u8 = @truncate(@as(u32, @bitCast(c.clc.challenge)) ^ seq);
    const from = @as(i64, msg.readcount) + c.CL_DECODE_START;
    if (msg.cursize <= from) return;
    xorWith(msg.data, cast(usize, from), cast(usize, msg.cursize), key, s);
}

export fn CL_Netchan_TransmitNextFragment(chan: *c.netchan_t) void {
    c.Netchan_TransmitNextFragment(chan);
}

export fn CL_Netchan_Transmit(chan: *c.netchan_t, msg: *c.msg_t) void {
    c.MSG_WriteByte(msg, c.clc_EOF);
    encode(msg);
    c.Netchan_Transmit(chan, msg.cursize, msg.data);
}

export fn CL_Netchan_Process(chan: *c.netchan_t, msg: *c.msg_t) c.qboolean {
    if (c.Netchan_Process(chan, msg) == 0) return 0;
    decode(msg);
    return 1;
}
