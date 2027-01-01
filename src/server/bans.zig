//! The game's list of banned addresses, and who takes those off whose time is
//! over.
//!
//! Urban Terror 4.3.4 does that in every move of every player: it asks for
//! the time of day and goes through all 4096 places of the list, banned or
//! not.  The times are in minutes.  With 32 players that was more than a third
//! of all the server did.  So when the server loads that version of the game,
//! it puts a call to itself where the game calls that function, and does the
//! same thing once a server frame.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const Fix = @import("botaid.zig").Fix;

/// The system call put in the function's place: no number of the game's own
pub const call = 700;

/// func150692's only call of func252067, which takes and returns nothing.
/// (System call n is function -1 - n.)
const fix: Fix = .{ .crc = 0x5a001c44, .at = 445579, .was = 252067, .is = @bitCast(@as(i32, -1 - call)) };

/// Where the list is in that version's memory
pub const at = 36275956;
/// A banned address, in the game's list
pub const Ban = extern struct {
    /// its four numbers; -1: nobody
    address: i32,
    /// the minute of the year it ends, in the server's time zone; -1: never
    ends: u32,
    port: i32,
};
pub const count = 4096;

/// The game now loaded calls the server for this
var ours = false;
/// the server's time when it was last done
var done: ?c_int = null;

/// Another game is about to be loaded
pub fn forget() void {
    ours = false;
    done = null;
}

/// The game starts again, with its memory as new
pub fn restart() void {
    done = null;
}

/// The game's code, before it is compiled; crc: its own, unchanged
pub fn fixGame(code: []u8, crc: u32) void {
    ours = fix.put(code, crc);
}

/// Whether a system call is this one
pub fn is(number: isize) bool {
    return ours and number == call;
}

/// Whether it's time to look, for a move at this server time
pub fn due(time: c_int) bool {
    if (done == time) return false;
    done = time;
    return true;
}

/// func251995: the minute of the year
pub fn minute(now: *const c.qtime_t) u32 {
    return @bitCast(now.tm_yday *% 1440 +% now.tm_hour *% 60 +% now.tm_min);
}

/// func252067's loop: a ban that ended before this minute is taken off
pub fn expire(list: []align(1) Ban, now: u32) void {
    for (list) |*ban| {
        if (ban.address != -1 and ban.ends < now) ban.address = -1;
    }
}
