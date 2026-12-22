//! The bots' elementary actions (be_ea.c): what a bot presses, where it goes
//! and looks, put in its input for the frame, which the game then asks for;
//! and the commands it gives as a client.
//!
//! A fault of the C, fixed here and in the C (tested in chat_test.zig): any
//! client's number was taken, and what is outside the inputs written.  Such
//! a call does nothing now.
//!
//! Not ported, as nothing calls them: EA_Tell, EA_UseItem, EA_DropItem,
//! EA_UseInv, EA_DropInv.

const cast = @import("cast").cast;
const c = @import("botlib_c");

const MAX_USERMOVE = 400;
/// kept over EA_ResetInput: a jump isn't held two frames
const ACTION_JUMPEDLASTFRAME = 128;

var botinputs: []c.bot_input_t = &.{};

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn inputOf(client: c_int) ?*c.bot_input_t {
    if (client < 0 or botinputs.len <= cast(usize, client)) return null;
    return &botinputs[cast(usize, client)];
}

fn press(client: c_int, action: c_int) void {
    const bi = inputOf(client) orelse return;
    bi.actionflags |= action;
}

export fn EA_Say(client: c_int, s: [*c]u8) void {
    c.botimport.BotClientCommand.?(client, c.va(str("say %s"), s));
}
export fn EA_SayTeam(client: c_int, s: [*c]u8) void {
    c.botimport.BotClientCommand.?(client, c.va(str("say_team %s"), s));
}
export fn EA_Command(client: c_int, command: [*c]u8) void {
    c.botimport.BotClientCommand.?(client, command);
}

export fn EA_Action(client: c_int, action: c_int) void {
    press(client, action);
}
export fn EA_Gesture(client: c_int) void {
    press(client, c.ACTION_GESTURE);
}
export fn EA_Attack(client: c_int) void {
    press(client, c.ACTION_ATTACK);
}
export fn EA_Talk(client: c_int) void {
    press(client, c.ACTION_TALK);
}
export fn EA_Use(client: c_int) void {
    press(client, c.ACTION_USE);
}
export fn EA_Respawn(client: c_int) void {
    press(client, c.ACTION_RESPAWN);
}
export fn EA_Crouch(client: c_int) void {
    press(client, c.ACTION_CROUCH);
}
export fn EA_Walk(client: c_int) void {
    press(client, c.ACTION_WALK);
}
export fn EA_MoveUp(client: c_int) void {
    press(client, c.ACTION_MOVEUP);
}
export fn EA_MoveDown(client: c_int) void {
    press(client, c.ACTION_MOVEDOWN);
}
export fn EA_MoveForward(client: c_int) void {
    press(client, c.ACTION_MOVEFORWARD);
}
export fn EA_MoveBack(client: c_int) void {
    press(client, c.ACTION_MOVEBACK);
}
export fn EA_MoveLeft(client: c_int) void {
    press(client, c.ACTION_MOVELEFT);
}
export fn EA_MoveRight(client: c_int) void {
    press(client, c.ACTION_MOVERIGHT);
}

/// a jump, or not when it jumped the last frame
fn jump(client: c_int, action: c_int) void {
    const bi = inputOf(client) orelse return;
    if (bi.actionflags & ACTION_JUMPEDLASTFRAME != 0) {
        bi.actionflags &= ~action;
    } else {
        bi.actionflags |= action;
    }
}
export fn EA_Jump(client: c_int) void {
    jump(client, c.ACTION_JUMP);
}
export fn EA_DelayedJump(client: c_int) void {
    jump(client, c.ACTION_DELAYEDJUMP);
}

export fn EA_SelectWeapon(client: c_int, weapon: c_int) void {
    const bi = inputOf(client) orelse return;
    bi.weapon = weapon;
}

export fn EA_Move(client: c_int, dir: [*c]f32, speed: f32) void {
    const bi = inputOf(client) orelse return;
    bi.dir = dir[0..3].*;
    bi.speed = if (MAX_USERMOVE < speed) MAX_USERMOVE else if (speed < -MAX_USERMOVE) -MAX_USERMOVE else speed;
}

export fn EA_View(client: c_int, viewangles: [*c]f32) void {
    const bi = inputOf(client) orelse return;
    bi.viewangles = viewangles[0..3].*;
}

/// (does nothing, as in the C: the game asks for the input instead)
export fn EA_EndRegular(client: c_int, thinktime: f32) void {
    _ = client;
    _ = thinktime;
}

export fn EA_GetInput(client: c_int, thinktime: f32, input: *c.bot_input_t) void {
    const bi = inputOf(client) orelse return;
    bi.thinktime = thinktime;
    input.* = bi.*;
}

/// for the next frame; the view and weapon stay
export fn EA_ResetInput(client: c_int) void {
    const bi = inputOf(client) orelse return;
    bi.thinktime = 0;
    bi.dir = .{ 0, 0, 0 };
    bi.speed = 0;
    bi.actionflags = if (bi.actionflags & c.ACTION_JUMP != 0) ACTION_JUMPEDLASTFRAME else 0;
}

export fn EA_Setup() c_int {
    const n = cast(usize, @max(@as(c_int, 0), c.botlibglobals.maxclients));
    const block = c.GetClearedHunkMemory(cast(c_ulong, n * @sizeOf(c.bot_input_t)));
    botinputs = if (block) |p| @as([*]c.bot_input_t, @ptrCast(@alignCast(p)))[0..n] else &.{};
    return c.BLERR_NOERROR;
}

export fn EA_Shutdown() void {
    if (botinputs.len != 0) c.FreeMemory(botinputs.ptr);
    botinputs = &.{};
}
