//! The queue of sv_fairMode (src/server/fairmode.zig): players' moves in the
//! order of the moment that was on each player's screen, not in the order they
//! arrive.
//!
//! Each waits until that moment is `wait` ago, by when those of everyone whose
//! connection isn't slower than that are here.  One that comes later than that
//! is next at once.
const std = @import("std");

pub fn Queue(comptime Command: type, comptime players: usize, comptime each: usize) type {
    return struct {
        const Self = @This();
        pub const Item = struct { player: usize, moment: i64, command: Command };

        items: [2 * players * each]Item = undefined,
        /// those that wait are items[first..end]
        first: usize = 0,
        end: usize = 0,
        /// how many of each player's
        waiting: [players]usize = @splat(0),
        random: std.Random.DefaultPrng = std.Random.DefaultPrng.init(1),

        pub fn isEmpty(q: *const Self) bool {
            return q.first == q.end;
        }

        pub fn clear(q: *Self) void {
            q.first = 0;
            q.end = 0;
            q.waiting = @splat(0);
        }

        /// False if too many of the player's wait
        pub fn add(q: *Self, item: Item) bool {
            if (each <= q.waiting[item.player]) return false;
            if (q.items.len <= q.end) {
                const count = q.end - q.first; // half of the room, at most
                @memcpy(q.items[0..count], q.items[q.first..q.end]);
                q.first = 0;
                q.end = count;
            }
            var at = q.end;
            // two of the same moment: by lot, not by who has the lower ping
            const before = q.random.random().boolean();
            while (q.first < at) : (at -= 1) {
                const other = q.items[at - 1];
                if (other.moment < item.moment) break;
                if (other.moment == item.moment and (other.player == item.player or !before)) break;
                q.items[at] = other;
            }
            q.items[at] = item;
            q.end += 1;
            q.waiting[item.player] += 1;
            return true;
        }

        /// The next to run, if its time has come
        pub fn next(q: *Self, now: i64, wait: i64) ?Item {
            if (q.isEmpty() or now - q.items[q.first].moment < wait) return null;
            const item = q.items[q.first];
            q.first += 1;
            q.waiting[item.player] -= 1;
            return item;
        }
    };
}

/// The value that so many in a hundred don't exceed: a few that came late don't
/// change the one in the middle
pub fn percentile(comptime n: usize, values: [n]i32, part: usize) i32 {
    var sorted = values;
    std.mem.sort(i32, &sorted, {}, std.sort.asc(i32));
    return sorted[@min(n * part / 100, n - 1)];
}
