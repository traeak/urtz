//! Input into commands: Zig replacement for code/client/cl_input.c.  The
//! +forward/-forward style key commands track which keys hold each button
//! down and for how long (IN_*, CL_KeyState); the mouse and joystick events
//! gather movement (CL_MouseEvent, CL_JoystickEvent); and each frame
//! CL_SendCmd turns all of it into a usercmd_t (the angles, the moves, the
//! buttons) and, when cl_maxpackets allows, CL_WritePacket sends the
//! server the unacknowledged reliable commands and the last few usercmds,
//! delta-compressed under a key.  The client state (cl, clc, cls) comes
//! from code/client/client.h, translated by build.zig.
//!
//! The same as the C, which src/client/input_test.zig compares against
//! (code/client/cl_input.c with these bugs fixed the same way):
//!  - A frame that took no time (frame_msec 0) with a key held made
//!    CL_KeyState 0/0, a NaN, which got past its clamps; CL_KeyMove's int
//!    conversion made that INT_MIN on x86, so a held +forward sent a full
//!    speed move backwards.  It is 0 now.  (Com_Frame waits a millisecond a
//!    frame, so the engine shouldn't make one.)
//!  - A float past an int's range (a mouse move under big sensitivity or
//!    acceleration cvars on its way to ClampChar, angles into ANGLE2SHORT,
//!    the debug graph's turn) had no defined int: x86 makes it INT_MIN, so
//!    a hard move right strafed full left.  They saturate now, and a NaN is
//!    0 (toInt, CL_FloatToInt in the C).
//!
//! Known and not fixed (the same in both): CL_CmdButtons sends buttons 0 to
//! 14, so +button15 is registered but never reaches the server (as in
//! Quake III); the mouse's sums wrap; and CL_WritePacket resends every
//! reliable command from clc.reliableAcknowledge, which the server's
//! message parsing keeps within MAX_RELIABLE_COMMANDS of the sequence.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn atoi(s: [*c]const u8) c_int;
extern fn sqrt(x: f64) f64;
extern fn powf(x: f32, y: f32) f32;
extern fn expf(x: f32) f32;

const qtrue = c.qtrue;
const qfalse = c.qfalse;
const PITCH = c.PITCH;
const YAW = c.YAW;

/// how long this frame took, 200 at most (msec)
export var frame_msec: c_uint = 0;
export var old_com_frameTime: c_int = 0;

// the buttons the key commands hold down
export var in_left: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_right: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_forward: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_back: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_lookup: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_lookdown: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_moveleft: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_moveright: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_strafe: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_speed: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_up: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_down: c.kbutton_t = std.mem.zeroes(c.kbutton_t);
export var in_buttons: [16]c.kbutton_t align(16) = std.mem.zeroes([16]c.kbutton_t);
export var in_mlooking: c.qboolean = qfalse;

// cl_main.c's CL_Init gets these
export var cl_upspeed: [*c]c.cvar_t = null;
export var cl_forwardspeed: [*c]c.cvar_t = null;
export var cl_sidespeed: [*c]c.cvar_t = null;
export var cl_yawspeed: [*c]c.cvar_t = null;
export var cl_pitchspeed: [*c]c.cvar_t = null;
export var cl_run: [*c]c.cvar_t = null;
export var cl_anglespeedkey: [*c]c.cvar_t = null;

/// f as an int: saturated past an int's range, 0 for a NaN (see the header)
fn toInt(f: f32) c_int {
    if (std.math.isNan(f)) return 0;
    if (2147483648.0 <= f) return std.math.maxInt(c_int);
    if (f < -2147483648.0) return std.math.minInt(c_int);
    return cast(c_int, f);
}

fn float(i: anytype) f32 {
    return cast(f32, i);
}

// ---- the key buttons -------------------------------------------------------
//
// Two keys (say, mouse button 1 and control) can hold the same button; it
// lets go when both have.  A key's command has its key number as argv(1),
// to match it with its release, and the event's time as argv(2), so a press
// and release within a frame count for the time between.

fn mlookDown() callconv(.c) void {
    in_mlooking = qtrue;
}

fn mlookUp() callconv(.c) void {
    in_mlooking = qfalse;
    if (c.cl_freelook.*.integer == 0) IN_CenterView();
}

fn keyDown(b: *c.kbutton_t) void {
    const s = c.Cmd_Argv(1);
    // no key: typed at the console, held until a release with none
    const k: c_int = if (s[0] != 0) atoi(s) else -1;
    if (k == b.down[0] or k == b.down[1]) return; // the key repeating
    if (b.down[0] == 0) {
        b.down[0] = k;
    } else if (b.down[1] == 0) {
        b.down[1] = k;
    } else {
        c.Com_Printf("Three keys down for a button!\n");
        return;
    }
    if (b.active != 0) return; // still down
    b.downtime = @bitCast(atoi(c.Cmd_Argv(2)));
    b.active = qtrue;
    b.wasPressed = qtrue;
}

fn keyUp(b: *c.kbutton_t) void {
    const s = c.Cmd_Argv(1);
    if (s[0] == 0) {
        // typed at the console: let go of everything, to unstick it
        b.down = .{ 0, 0 };
        b.active = qfalse;
        return;
    }
    const k = atoi(s);
    if (b.down[0] == k) {
        b.down[0] = 0;
    } else if (b.down[1] == k) {
        b.down[1] = 0;
    } else {
        return; // a release without its press (passed through a menu)
    }
    if (b.down[0] != 0 or b.down[1] != 0) return; // the other key holds it
    b.active = qfalse;
    const uptime: c_uint = @bitCast(atoi(c.Cmd_Argv(2)));
    if (uptime != 0) {
        b.msec +%= uptime -% b.downtime;
    } else {
        b.msec +%= frame_msec / 2;
    }
    b.active = qfalse;
}

/// The +name/-name commands of a button
fn Button(comptime b: *c.kbutton_t) type {
    return struct {
        fn down() callconv(.c) void {
            keyDown(b);
        }
        fn up() callconv(.c) void {
            keyUp(b);
        }
    };
}

/// CL_KeyState: the part of the frame the key was down, 0 to 1
export fn CL_KeyState(key: *c.kbutton_t) f32 {
    var msec: c_int = @bitCast(key.msec);
    key.msec = 0;
    if (key.active != 0) {
        // still down
        if (key.downtime == 0) {
            msec = c.com_frameTime;
        } else {
            msec = @bitCast(@as(c_uint, @bitCast(msec)) +% (@as(c_uint, @bitCast(c.com_frameTime)) -% key.downtime));
        }
        key.downtime = @bitCast(c.com_frameTime);
    }
    var val = float(msec) / float(frame_msec);
    if (!(0 <= val)) val = 0; // (a NaN too: see the header)
    if (1 < val) val = 1;
    return val;
}

export fn IN_CenterView() callconv(.c) void {
    c.cl.viewangles[PITCH] = cast(f32, -(cast(f64, c.cl.snap.ps.delta_angles[PITCH]) * (360.0 / 65536.0)));
}

// ---- the usercmd ----------------------------------------------------------

/// The turn a frame of keys or joystick makes at speed 1
fn angleSpeed() f32 {
    const t = 0.001 * cast(f64, c.cls.frametime);
    return cast(f32, if (in_speed.active != 0) t * cl_anglespeedkey.*.value else t);
}

/// CL_AdjustAngles: turns the view by the keys
fn adjustAngles() void {
    const speed = angleSpeed();
    if (in_strafe.active == 0) {
        c.cl.viewangles[YAW] -= speed * cl_yawspeed.*.value * CL_KeyState(&in_right);
        c.cl.viewangles[YAW] += speed * cl_yawspeed.*.value * CL_KeyState(&in_left);
    }
    c.cl.viewangles[PITCH] -= speed * cl_pitchspeed.*.value * CL_KeyState(&in_lookup);
    c.cl.viewangles[PITCH] += speed * cl_pitchspeed.*.value * CL_KeyState(&in_lookdown);
}

/// Running: the speed key's opposite of cl_run
fn running() bool {
    return (in_speed.active ^ @as(c_uint, @bitCast(cl_run.*.integer))) != 0;
}

/// CL_KeyMove: the moves the keys make
fn keyMove(cmd: *c.usercmd_t) void {
    // the walking flag keeps the animations steady while speeding up and
    // slowing down
    var movespeed: c_int = undefined;
    if (running()) {
        movespeed = 127;
        cmd.buttons &= ~@as(c_int, c.BUTTON_WALKING);
    } else {
        cmd.buttons |= c.BUTTON_WALKING;
        movespeed = 64;
    }
    const ms = float(movespeed);
    var forward: c_int = 0;
    var side: c_int = 0;
    var up: c_int = 0;
    if (in_strafe.active != 0) {
        side = toInt(float(side) + ms * CL_KeyState(&in_right));
        side = toInt(float(side) - ms * CL_KeyState(&in_left));
    }
    side = toInt(float(side) + ms * CL_KeyState(&in_moveright));
    side = toInt(float(side) - ms * CL_KeyState(&in_moveleft));
    up = toInt(float(up) + ms * CL_KeyState(&in_up));
    up = toInt(float(up) - ms * CL_KeyState(&in_down));
    forward = toInt(float(forward) + ms * CL_KeyState(&in_forward));
    forward = toInt(float(forward) - ms * CL_KeyState(&in_back));
    cmd.forwardmove = c.ClampChar(forward);
    cmd.rightmove = c.ClampChar(side);
    cmd.upmove = c.ClampChar(up);
}

/// CL_MouseEvent: the ui or cgame gets the mouse while it catches keys;
/// otherwise the move adds up for the next usercmd
export fn CL_MouseEvent(dx: c_int, dy: c_int, time: c_int) void {
    _ = time;
    if (c.cls.keyCatchers & c.KEYCATCH_UI != 0) {
        _ = c.VM_Call(c.uivm, c.UI_MOUSE_EVENT, dx, dy);
    } else if (c.cls.keyCatchers & c.KEYCATCH_CGAME != 0) {
        _ = c.VM_Call(c.cgvm, c.CG_MOUSE_EVENT, dx, dy);
    } else {
        const i: usize = cast(usize, c.cl.mouseIndex);
        c.cl.mouseDx[i] +%= dx;
        c.cl.mouseDy[i] +%= dy;
    }
}

/// CL_JoystickEvent: an axis stays where it was set until set again
export fn CL_JoystickEvent(axis: c_int, value: c_int, time: c_int) void {
    _ = time;
    if (axis < 0 or c.MAX_JOYSTICK_AXIS <= axis) Com_Error(c.ERR_DROP, "CL_JoystickEvent: bad axis %i", axis);
    c.cl.joystickAxis[cast(usize, axis)] = value;
}

/// CL_JoystickMove
fn joystickMove(cmd: *c.usercmd_t) void {
    const axis = &c.cl.joystickAxis;
    if (!running()) cmd.buttons |= c.BUTTON_WALKING;
    const anglespeed = angleSpeed();
    if (in_strafe.active == 0) {
        c.cl.viewangles[YAW] += anglespeed * cl_yawspeed.*.value * float(axis[c.AXIS_SIDE]);
    } else {
        cmd.rightmove = c.ClampChar(@as(c_int, cmd.rightmove) +% axis[c.AXIS_SIDE]);
    }
    if (in_mlooking != 0) {
        c.cl.viewangles[PITCH] += anglespeed * cl_pitchspeed.*.value * float(axis[c.AXIS_FORWARD]);
    } else {
        cmd.forwardmove = c.ClampChar(@as(c_int, cmd.forwardmove) +% axis[c.AXIS_FORWARD]);
    }
    cmd.upmove = c.ClampChar(@as(c_int, cmd.upmove) +% axis[c.AXIS_UP]);
}

/// CL_MouseMove: the mouse's move since the last usercmd, through the
/// sensitivity and acceleration cvars, turning the view or moving
fn mouseMove(cmd: *c.usercmd_t) void {
    var mx: f32 = undefined;
    var my: f32 = undefined;
    if (c.m_filter.*.integer != 0) {
        mx = float(c.cl.mouseDx[0] +% c.cl.mouseDx[1]) * 0.5;
        my = float(c.cl.mouseDy[0] +% c.cl.mouseDy[1]) * 0.5;
    } else {
        const i: usize = cast(usize, c.cl.mouseIndex);
        mx = float(c.cl.mouseDx[i]);
        my = float(c.cl.mouseDy[i]);
    }
    c.cl.mouseIndex ^= 1;
    const i: usize = cast(usize, c.cl.mouseIndex);
    c.cl.mouseDx[i] = 0;
    c.cl.mouseDy[i] = 0;

    if (mx == 0.0 and my == 0.0) return;

    const sens = c.cl_sensitivity.*.value;
    const accel = c.cl_mouseAccel.*.value;
    const fm: f64 = float(frame_msec);
    if (accel != 0.0) {
        if (c.cl_mouseAccelStyle.*.integer == 0) {
            const rate: f32 = cast(f32, sqrt(mx * mx + my * my) / fm);
            const accelSensitivity = sens + rate * accel;
            mx *= accelSensitivity;
            my *= accelSensitivity;
            if (c.cl_showMouseRate.*.integer != 0)
                c.Com_Printf("rate: %f, accelSensitivity: %f\n", @as(f64, rate), @as(f64, accelSensitivity));
        } else {
            // the sensitivity stays much the same at low speeds
            const offset = c.cl_mouseAccelOffset.*.value;
            const rate = [2]f32{ cast(f32, @abs(@as(f64, mx)) / fm), cast(f32, @abs(@as(f64, my)) / fm) };
            var power: [2]f32 = undefined;
            if (c.cl_mouseAccelStyle.*.integer == 1) {
                // cl_mouseAccel shapes the curve as a power;
                // cl_mouseAccelOffset is the rate that doubles the move
                power[0] = powf(rate[0] / offset, accel);
                power[1] = powf(rate[1] / offset, accel);
                mx = sens * (mx + (if (mx < 0) -power[0] else power[0]) * offset);
                my = sens * (my + (if (my < 0) -power[1] else power[1]) * offset);
            } else {
                // style 2, a smooth limit: cl_mouseAccel the most to add to
                // the sensitivity, cl_mouseAccelOffset the rate adding half
                power[0] = 1.0 / (1.0 + expf(8.0 * (1.0 - rate[0] / offset)));
                power[1] = 1.0 / (1.0 + expf(8.0 * (1.0 - rate[1] / offset)));
                mx *= sens * (1.0 + accel * power[0]);
                my *= sens * (1.0 + accel * power[1]);
            }
            if (c.cl_showMouseRate.*.integer != 0)
                c.Com_Printf("ratex: %f, ratey: %f, powx: %f, powy: %f\n", @as(f64, rate[0]), @as(f64, rate[1]), @as(f64, power[0]), @as(f64, power[1]));
        }
    } else {
        mx *= sens;
        my *= sens;
    }

    // the cgame's zoom
    mx *= c.cl.cgameSensitivity;
    my *= c.cl.cgameSensitivity;

    if (in_strafe.active != 0) {
        cmd.rightmove = c.ClampChar(toInt(float(cmd.rightmove) + c.m_side.*.value * mx));
    } else {
        c.cl.viewangles[YAW] -= c.m_yaw.*.value * mx;
    }
    if ((in_mlooking != 0 or c.cl_freelook.*.integer != 0) and in_strafe.active == 0) {
        c.cl.viewangles[PITCH] += c.m_pitch.*.value * my;
    } else {
        cmd.forwardmove = c.ClampChar(toInt(float(cmd.forwardmove) - c.m_forward.*.value * my));
    }
}

/// CL_CmdButtons: a button pressed and let go within the frame still counts
fn cmdButtons(cmd: *c.usercmd_t) void {
    for (in_buttons[0..15], 0..) |*b, i| {
        if (b.active != 0 or b.wasPressed != 0) cmd.buttons |= @as(c_int, 1) << @intCast(i);
        b.wasPressed = qfalse;
    }
    if (c.cls.keyCatchers != 0 and c.cls.keyCatchers & c.KEYCATCH_RADIO == 0) cmd.buttons |= c.BUTTON_TALK;
    // any key at all down, bound or not, for the game
    if (c.anykeydown != 0 and c.cls.keyCatchers == 0) cmd.buttons |= c.BUTTON_ANY;
}

/// CL_FinishMove: the weapon the cgame chose, the server time (so the
/// server can tell how far the move goes) and the angles
fn finishMove(cmd: *c.usercmd_t) void {
    cmd.weapon = @truncate(@as(c_uint, @bitCast(c.cl.cgameUserCmdValue)));
    cmd.serverTime = c.cl.serverTime;
    for (0..3) |i| cmd.angles[i] = angle2short(c.cl.viewangles[i]);
}

fn angle2short(x: f32) c_int {
    return toInt(x * 65536.0 / 360.0) & 65535;
}

/// abs(toInt(f)), wrapping as the C's does
fn absInt(f: f32) c_int {
    return @bitCast(@abs(toInt(f)));
}

/// CL_CreateCmd
fn createCmd() c.usercmd_t {
    const oldAngles = c.cl.viewangles;
    adjustAngles();
    var cmd = std.mem.zeroes(c.usercmd_t);
    cmdButtons(&cmd);
    keyMove(&cmd);
    mouseMove(&cmd);
    joystickMove(&cmd);
    // a frame turns the pitch 90 degrees at most
    if (90 < c.cl.viewangles[PITCH] - oldAngles[PITCH]) {
        c.cl.viewangles[PITCH] = oldAngles[PITCH] + 90;
    } else if (90 < oldAngles[PITCH] - c.cl.viewangles[PITCH]) {
        c.cl.viewangles[PITCH] = oldAngles[PITCH] - 90;
    }
    finishMove(&cmd);
    // graphs of the turn, for testing the mouse
    const debug = c.cl_debugMove.*.integer;
    if (debug == 1) c.SCR_DebugGraph(float(absInt(c.cl.viewangles[YAW] - oldAngles[YAW])), 0);
    if (debug == 2) c.SCR_DebugGraph(float(absInt(c.cl.viewangles[PITCH] - oldAngles[PITCH])), 0);
    return cmd;
}

/// CL_CreateNewCommands: this frame's usercmd, once there's a gamestate
fn createNewCommands() void {
    if (c.cls.state < c.CA_PRIMED) return;
    frame_msec = @bitCast(c.com_frameTime -% old_com_frameTime);
    // under 5fps, the rest of a hitch would make a sudden move
    if (200 < frame_msec) frame_msec = 200;
    old_com_frameTime = c.com_frameTime;
    c.cl.cmdNumber +%= 1;
    c.cl.cmds[cast(usize, c.cl.cmdNumber & c.CMD_MASK)] = createCmd();
}

/// CL_ReadyToSendPacket: false while over cl_maxpackets (the commands go in
/// the next packet, a header saved and better delta compression)
fn readyToSendPacket() bool {
    if (c.clc.demoplaying != 0 or c.cls.state == c.CA_CINEMATIC) return false;
    const downloading = c.clc.downloadTempName[0] != 0;
    const since = c.cls.realtime -% c.clc.lastPacketSentTime;
    // downloading: 50ms between packets at least
    if (downloading and since < 50) return false;
    // no gamestate yet: a packet a second
    if (c.cls.state != c.CA_ACTIVE and c.cls.state != c.CA_PRIMED and !downloading and since < 1000) return false;
    // every frame for loopback, and for LAN if cl_lanForcePackets
    if (c.clc.netchan.remoteAddress.type == c.NA_LOOPBACK) return true;
    if (c.cl_lanForcePackets.*.integer != 0 and c.Sys_IsLANAddress(c.clc.netchan.remoteAddress) != 0) return true;
    if (c.cl_maxpackets.*.integer < 15) {
        c.Cvar_Set("cl_maxpackets", "15");
    } else if (125 < c.cl_maxpackets.*.integer) {
        c.Cvar_Set("cl_maxpackets", "125");
    }
    const old: usize = cast(usize, (c.clc.netchan.outgoingSequence -% 1) & c.PACKET_MASK);
    const delta = c.cls.realtime -% c.cl.outPackets[old].p_realtime;
    return @divTrunc(1000, c.cl_maxpackets.*.integer) <= delta;
}

/// CL_WritePacket: a packet to the server with the reliable commands it
/// hasn't acknowledged and the usercmds since the cl_packetdup'th packet
/// back:
///   4 sequence, 2 qport (both the netchan's), 4 serverid, 4 the last
///   server message, 4 clc.serverCommandSequence, the reliable commands,
///   1 clc_move or clc_moveNoDelta, 1 count, the usercmds
export fn CL_WritePacket() void {
    if (c.clc.demoplaying != 0 or c.cls.state == c.CA_CINEMATIC) return;

    var nullcmd = std.mem.zeroes(c.usercmd_t);
    var oldcmd: *c.usercmd_t = &nullcmd;
    var buf: c.msg_t = undefined;
    var data: [c.MAX_MSGLEN]u8 = undefined;
    c.MSG_Init(&buf, &data, data.len);
    c.MSG_Bitstream(&buf);
    // the serverId, so the server can tell this is from its gamestate; the
    // last message, for its delta compression and to tell a gamestate lost
    c.MSG_WriteLong(&buf, c.cl.serverId);
    c.MSG_WriteLong(&buf, c.clc.serverMessageSequence);
    c.MSG_WriteLong(&buf, c.clc.serverCommandSequence);

    var i = c.clc.reliableAcknowledge +% 1;
    while (i <= c.clc.reliableSequence) : (i += 1) {
        c.MSG_WriteByte(&buf, c.clc_clientCommand);
        c.MSG_WriteLong(&buf, i);
        c.MSG_WriteString(&buf, &c.clc.reliableCommands[cast(usize, i & (c.MAX_RELIABLE_COMMANDS - 1))]);
    }

    // the usercmds of the last few packets too, so a couple lost in a row
    // lose no moves
    if (c.cl_packetdup.*.integer < 0) {
        c.Cvar_Set("cl_packetdup", "0");
    } else if (5 < c.cl_packetdup.*.integer) {
        c.Cvar_Set("cl_packetdup", "5");
    }
    const oldPacketNum: usize = cast(usize, (c.clc.netchan.outgoingSequence -% 1 -% c.cl_packetdup.*.integer) & c.PACKET_MASK);
    var count = c.cl.cmdNumber -% c.cl.outPackets[oldPacketNum].p_cmdNumber;
    if (c.MAX_PACKET_USERCMDS < count) {
        count = c.MAX_PACKET_USERCMDS;
        c.Com_Printf("MAX_PACKET_USERCMDS\n");
    }
    if (1 <= count) {
        if (c.cl_showSend.*.integer != 0) c.Com_Printf("(%i)", count);
        if (c.cl_nodelta.*.integer != 0 or c.cl.snap.valid == 0 or c.clc.demowaiting != 0 or
            c.clc.serverMessageSequence != c.cl.snap.messageNum)
        {
            c.MSG_WriteByte(&buf, c.clc_moveNoDelta);
        } else {
            c.MSG_WriteByte(&buf, c.clc_move);
        }
        c.MSG_WriteByte(&buf, count);
        // the key: the checksum feed, the message acknowledged and the last
        // server command acknowledged
        const key = c.clc.checksumFeed ^ c.clc.serverMessageSequence ^
            c.Com_HashKey(&c.clc.serverCommands[cast(usize, c.clc.serverCommandSequence & (c.MAX_RELIABLE_COMMANDS - 1))], 32);
        var n: c_int = 0;
        while (n < count) : (n += 1) {
            const cmd = &c.cl.cmds[cast(usize, (c.cl.cmdNumber -% count +% n +% 1) & c.CMD_MASK)];
            c.MSG_WriteDeltaUsercmdKey(&buf, key, oldcmd, cmd);
            oldcmd = cmd;
        }
    }

    const packet = &c.cl.outPackets[cast(usize, c.clc.netchan.outgoingSequence & c.PACKET_MASK)];
    packet.p_realtime = c.cls.realtime;
    packet.p_serverTime = oldcmd.serverTime;
    packet.p_cmdNumber = c.cl.cmdNumber;
    c.clc.lastPacketSentTime = c.cls.realtime;
    if (c.cl_showSend.*.integer != 0) c.Com_Printf("%i ", buf.cursize);
    c.CL_Netchan_Transmit(&c.clc.netchan, &buf);
    // the client's packets shouldn't need fragments; any go at once (a
    // burst, which winsock dislikes)
    while (c.clc.netchan.unsentFragments != 0) {
        c.Com_DPrintf("WARNING: #462 unsent fragments (not supposed to happen!)\n");
        c.CL_Netchan_TransmitNextFragment(&c.clc.netchan);
    }
}

/// CL_SendCmd: each frame, connected and not paused, a usercmd, and a
/// packet when it's time for one (the usercmds go on during a demo)
export fn CL_SendCmd() void {
    if (c.cls.state < c.CA_CONNECTED) return;
    if (c.com_sv_running.*.integer != 0 and c.sv_paused.*.integer != 0 and c.cl_paused.*.integer != 0) return;
    createNewCommands();
    if (!readyToSendPacket()) {
        if (c.cl_showSend.*.integer != 0) c.Com_Printf(". ");
        return;
    }
    CL_WritePacket();
}

const Command = struct { name: [*:0]const u8, f: *const fn () callconv(.c) void };

/// the commands, in the C's order
const commands = [_]Command{
    .{ .name = "centerview", .f = &IN_CenterView },
    .{ .name = "+moveup", .f = &Button(&in_up).down },
    .{ .name = "-moveup", .f = &Button(&in_up).up },
    .{ .name = "+movedown", .f = &Button(&in_down).down },
    .{ .name = "-movedown", .f = &Button(&in_down).up },
    .{ .name = "+left", .f = &Button(&in_left).down },
    .{ .name = "-left", .f = &Button(&in_left).up },
    .{ .name = "+right", .f = &Button(&in_right).down },
    .{ .name = "-right", .f = &Button(&in_right).up },
    .{ .name = "+forward", .f = &Button(&in_forward).down },
    .{ .name = "-forward", .f = &Button(&in_forward).up },
    .{ .name = "+back", .f = &Button(&in_back).down },
    .{ .name = "-back", .f = &Button(&in_back).up },
    .{ .name = "+lookup", .f = &Button(&in_lookup).down },
    .{ .name = "-lookup", .f = &Button(&in_lookup).up },
    .{ .name = "+lookdown", .f = &Button(&in_lookdown).down },
    .{ .name = "-lookdown", .f = &Button(&in_lookdown).up },
    .{ .name = "+strafe", .f = &Button(&in_strafe).down },
    .{ .name = "-strafe", .f = &Button(&in_strafe).up },
    .{ .name = "+moveleft", .f = &Button(&in_moveleft).down },
    .{ .name = "-moveleft", .f = &Button(&in_moveleft).up },
    .{ .name = "+moveright", .f = &Button(&in_moveright).down },
    .{ .name = "-moveright", .f = &Button(&in_moveright).up },
    .{ .name = "+speed", .f = &Button(&in_speed).down },
    .{ .name = "-speed", .f = &Button(&in_speed).up },
    .{ .name = "+attack", .f = &Button(&in_buttons[0]).down },
    .{ .name = "-attack", .f = &Button(&in_buttons[0]).up },
    .{ .name = "+button0", .f = &Button(&in_buttons[0]).down },
    .{ .name = "-button0", .f = &Button(&in_buttons[0]).up },
    .{ .name = "+button1", .f = &Button(&in_buttons[1]).down },
    .{ .name = "-button1", .f = &Button(&in_buttons[1]).up },
    .{ .name = "+button2", .f = &Button(&in_buttons[2]).down },
    .{ .name = "-button2", .f = &Button(&in_buttons[2]).up },
    .{ .name = "+button3", .f = &Button(&in_buttons[3]).down },
    .{ .name = "-button3", .f = &Button(&in_buttons[3]).up },
    .{ .name = "+button4", .f = &Button(&in_buttons[4]).down },
    .{ .name = "-button4", .f = &Button(&in_buttons[4]).up },
    .{ .name = "+button5", .f = &Button(&in_buttons[5]).down },
    .{ .name = "-button5", .f = &Button(&in_buttons[5]).up },
    .{ .name = "+button6", .f = &Button(&in_buttons[6]).down },
    .{ .name = "-button6", .f = &Button(&in_buttons[6]).up },
    .{ .name = "+button7", .f = &Button(&in_buttons[7]).down },
    .{ .name = "-button7", .f = &Button(&in_buttons[7]).up },
    .{ .name = "+button8", .f = &Button(&in_buttons[8]).down },
    .{ .name = "-button8", .f = &Button(&in_buttons[8]).up },
    .{ .name = "+button9", .f = &Button(&in_buttons[9]).down },
    .{ .name = "-button9", .f = &Button(&in_buttons[9]).up },
    .{ .name = "+button10", .f = &Button(&in_buttons[10]).down },
    .{ .name = "-button10", .f = &Button(&in_buttons[10]).up },
    .{ .name = "+button11", .f = &Button(&in_buttons[11]).down },
    .{ .name = "-button11", .f = &Button(&in_buttons[11]).up },
    .{ .name = "+button12", .f = &Button(&in_buttons[12]).down },
    .{ .name = "-button12", .f = &Button(&in_buttons[12]).up },
    .{ .name = "+button13", .f = &Button(&in_buttons[13]).down },
    .{ .name = "-button13", .f = &Button(&in_buttons[13]).up },
    .{ .name = "+button14", .f = &Button(&in_buttons[14]).down },
    .{ .name = "-button14", .f = &Button(&in_buttons[14]).up },
    .{ .name = "+mlook", .f = &mlookDown },
    .{ .name = "-mlook", .f = &mlookUp },
};

/// CL_InitInput
export fn CL_InitInput() void {
    for (commands) |cmd| c.Cmd_AddCommand(cmd.name, cmd.f);
    c.cl_nodelta = c.Cvar_Get("cl_nodelta", "0", 0);
    c.cl_debugMove = c.Cvar_Get("cl_debugMove", "0", 0);
}
