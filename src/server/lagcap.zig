//! sv_maxRewind: the most milliseconds a shot goes back in time.
//!
//! Urban Terror's game moves everyone back to where the shooter saw them
//! before it traces a shot, and then forward again.  How far is up to the
//! shooter's connection, for as long as the game remembers (20 server frames,
//! a second): someone with a ping of 400 hits those who took cover almost
//! half a second ago.  With this, a shot from longer ago than sv_maxRewind is
//! traced against where everyone was that long ago.
//!
//! The game goes back to its client's command_time less its nudge (the
//! player's ut_timenudge, 0 to 50).  It reads them in a shot after it has
//! unlinked the shooter and before its next system call, so command_time is
//! another one just then.  The move itself, which has the same time, isn't
//! touched: moves would be lost.
//!
//! Where those two are is only known for Urban Terror 4.3's qagame.qvm.  The
//! time has to be that of the move the game was just given; if it isn't, this
//! is another game, and is left alone.  With g_synchronousClients the game
//! doesn't shoot in a client's move, and nothing is limited.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;

/// in the game's gclient_t
pub const command_time = 6176;
pub const nudge = 716;
/// the game keeps a nudge in 0 to this
const nudge_max = 50;

/// whose move the game is running, and that move's time
var mover: ?c_int = null;
var move_time: c_int = 0;
/// a command_time that isn't the game's own now
var raised: ?struct { at: *align(1) c_int, was: c_int } = null;
/// this game has had the time where it should be
var known = false;
/// how often it hasn't, before that
var misses: usize = 0;
/// so many mean another game.  A few are normal: who respawns is unlinked
/// too, and has no time yet.
const misses_max = 10;

/// The game is about to be loaded, or loaded again
pub fn reset() void {
    mover = null;
    raised = null;
    known = false;
    misses = 0;
}

/// The game is about to run a client's move
pub fn begin(client: c_int, time: c_int) void {
    mover = client;
    move_time = time;
    raised = null; // an error may have ended the move before
}

/// The game has run it
pub fn end() void {
    restore();
    mover = null;
}

/// The game is making a system call: it has read the time
pub inline fn restore() void {
    if (raised) |r| {
        r.at.* = r.was;
        raised = null;
    }
}

/// The game has unlinked an entity: if that is the client whose move it runs,
/// it's about to shoot
pub fn unlinked(ent: [*c]const c.sharedEntity_t) void {
    const client = mover orelse return;
    if (ent.*.s.number != client) return;
    const most = c.sv_maxRewind.*.integer;
    if (most <= 0) return;

    const time = field(client, command_time) orelse return unknown();
    const back = field(client, nudge) orelse return unknown();
    if (time.* != move_time or back.* < 0 or nudge_max < back.*) return unknown();

    known = true;
    const least = c.sv.time -| most +| back.*;
    if (least <= time.*) return;
    raised = .{ .at = time, .was = time.* };
    time.* = least;
}

fn field(client: c_int, offset: usize) ?*align(1) c_int {
    if (cast(usize, @max(c.sv.gameClientSize, 0)) < offset + @sizeOf(c_int)) return null;
    const ps: [*c]c.playerState_t = c.SV_GameClientNum(client);
    return @ptrFromInt(@intFromPtr(ps) + offset);
}

fn unknown() void {
    if (known or misses_max <= misses) return;
    misses += 1;
    if (misses < misses_max) return;
    Com_Printf("sv_maxRewind doesn't work with this game: it isn't Urban Terror 4.3's\n");
}
