//! src/server/fairmode.zig and fair.zig (sv_fairMode): in which order moves are
//! carried out, with a clock, a network and players of the test's own.
const std = @import("std");
const testing = std.testing;
const cast = @import("cast").cast;
const c = @import("server_c");
const fair = @import("fair.zig");
const fairmode = @import("fairmode.zig");
const pingfloor = @import("pingfloor.zig");

export var sv: c.server_t = undefined;
export var svs: c.serverStatic_t = undefined;
fn Cvar(comptime name: []const u8) type {
    return struct {
        var cvar: c.cvar_t = undefined;
        var pointer: [*c]c.cvar_t = &cvar;
        comptime {
            @export(&pointer, .{ .name = name });
        }
        fn set(value: c_int) void {
            cvar = std.mem.zeroes(c.cvar_t);
            cvar.integer = value;
        }
    };
}
const fps = Cvar("sv_fps");
const least = Cvar("sv_pingFloor");
const rewind = Cvar("sv_maxRewind");
const dedicated = Cvar("com_dedicated");
const sv_running = Cvar("com_sv_running");
var mode: c.cvar_t = undefined;
var limit: c.cvar_t = undefined;

var clock: i64 = 0;
var until: i64 = 0;
export fn NetSim_Now() i64 {
    return clock;
}
export fn NetSim_HoldUntil(us: i64) void {
    until = us;
}
export fn NetSim_SendAll() void {}
var teams: [4]c_int = undefined;
export fn SV_GetClientTeam(slot: c_int) c_int {
    return teams[cast(usize, slot)];
}
var said: usize = 0;
export fn Com_Printf(_: [*:0]const u8, ...) void {
    said += 1;
}

const Done = struct { player: usize, named: c_int, at: i64 };
var done: [40000]Done = undefined;
var done_n: usize = 0;
export fn SV_ClientThink(client: *c.client_t, cmd: *const c.usercmd_t) void {
    std.debug.assert(client.lastUsercmd.serverTime < cmd.serverTime);
    client.lastUsercmd = cmd.*;
    done[done_n] = .{ .player = cast(usize, client - @as([*]c.client_t, svs.clients)), .named = cmd.serverTime, .at = @divTrunc(clock, 1000) };
    done_n += 1;
}

var clients: [4]c.client_t = undefined;

fn start() void {
    svs = std.mem.zeroes(c.serverStatic_t);
    sv = std.mem.zeroes(c.server_t);
    clients = @splat(std.mem.zeroes(c.client_t));
    svs.clients = &clients;
    svs.numClients = clients.len;
    fps.set(20);
    least.set(0);
    rewind.set(200);
    dedicated.set(1);
    sv_running.set(1);
    mode = std.mem.zeroes(c.cvar_t);
    mode.integer = 1;
    limit = std.mem.zeroes(c.cvar_t);
    limit.integer = 200;
    fairmode.cvar = &mode;
    fairmode.limit_cvar = &limit;
    fairmode.reset();
    pingfloor.stop();
    teams = @splat(c.TEAM_FREE);
    clock = 5_000_000;
    until = 0;
    done_n = 0;
    said = 0;
    for (&clients, 1..) |*cl, i| {
        cl.challenge = cast(c_int, i * 77);
        cl.netchan.remoteAddress.type = c.NA_IP;
        cl.netchan.outgoingSequence = 1;
        cl.snapshotMsec = 50;
    }
}

/// Someone with a connection.  What they have on the screen was the server's time
/// `draws` ms before, plus the way to them.
const Person = struct {
    ping: i64,
    draws: i64 = 60,
    /// says that it was so much older
    lie: i64 = 0,
    every: i64 = 8,
    /// for so long of every 200 ms nothing from them gets through until the end
    hiccup: i64 = 0,
    const Packet = struct { at: i64, value: i64 };
    const Way = struct {
        packets: [2048]Packet = undefined,
        first: usize = 0,
        end: usize = 0,
        fn send(w: *Way, at: i64, value: i64) void {
            w.packets[w.end % w.packets.len] = .{ .at = at, .value = value };
            w.end += 1;
        }
        fn arrived(w: *Way, at: i64) ?i64 {
            if (w.first == w.end or at < w.packets[w.first % w.packets.len].at) return null;
            defer w.first += 1;
            return w.packets[w.first % w.packets.len].value;
        }
    };
};

/// Runs the server for so many ms with those in its first slots; how old, on
/// average over the last second, each one's moves are when they are carried out,
/// from the moment that really was on the screen
fn play(comptime n: usize, people: [n]Person, ms: usize) [n]i64 {
    var down: [n]Person.Way = @splat(.{});
    var up: [n]Person.Way = @splat(.{});
    var acks: [n]Person.Way = @splat(.{});
    var has: [n]i64 = @splat(-1);
    var held: [n]i64 = @splat(0);
    for (0..n) |i| clients[i].state = c.CS_ACTIVE;
    const from = done_n;
    for (0..ms) |step| {
        clock += 1000;
        const t = @divTrunc(clock, 1000);
        for (&people, 0..) |*who, i| {
            const cl = &clients[i];
            while (down[i].arrived(t)) |sequence| {
                has[i] = sequence;
                held[i] = pingfloor.held(cl);
            }
            if (@mod(t + cast(i64, i), who.every) == 0 and 0 <= has[i]) {
                const goes = if (@mod(t, 200) < who.hiccup) t - @mod(t, 200) + who.hiccup else t;
                acks[i].send(goes + @divTrunc(who.ping, 2), has[i]);
                up[i].send(goes + @divTrunc(who.ping, 2), t - @divTrunc(who.ping, 2) - held[i] - who.draws - who.lie);
            }
            while (up[i].arrived(t)) |named| {
                pingfloor.answer(cl, cast(c_int, acks[i].arrived(t).?));
                var cmd = std.mem.zeroes(c.usercmd_t);
                cmd.serverTime = cast(c_int, named);
                if (cmd.serverTime <= fairmode.newest(cl)) continue;
                if (!fairmode.take(cl, &cmd)) SV_ClientThink(cl, &cmd);
                fairmode.run();
            }
        }
        if (step % 50 != 0) continue;
        fairmode.run();
        sv.time = cast(c_int, t);
        fairmode.frame();
        for (&people, 0..) |*who, i| {
            pingfloor.begin(&clients[i]);
            const leaves = @max(until, clock);
            pingfloor.end();
            down[i].send(@divTrunc(leaves, 1000) + @divTrunc(who.ping, 2), clients[i].netchan.outgoingSequence);
            clients[i].netchan.outgoingSequence += 1;
        }
    }
    var sum: [n]i64 = @splat(0);
    var count: [n]i64 = @splat(0);
    for (done[from..done_n]) |d| {
        if (d.at < @divTrunc(clock, 1000) - 1000) continue;
        sum[d.player] += d.at - d.named - people[d.player].lie;
        count[d.player] += 1;
    }
    for (&sum, count) |*s, k| s.* = @divTrunc(s.*, @max(k, 1));
    return sum;
}

fn expectClose(a: i64, b: i64, by: i64) !void {
    if (@abs(a - b) <= by) return;
    std.debug.print("{d} and {d}\n", .{ a, b });
    return error.NotClose;
}

test "both pings count equally long after what was on the screen" {
    start();
    mode.integer = 0;
    var old = play(2, .{ .{ .ping = 20 }, .{ .ping = 100 } }, 6000);
    try testing.expectEqual([2]i64{ 80, 160 }, old);
    start();
    old = play(2, .{ .{ .ping = 20 }, .{ .ping = 100 } }, 6000);
    try expectClose(old[0], old[1], 2);
    try expectClose(old[0], 166, 6);
    // the pictures are equally old too: held by half of the difference
    try expectClose(pingfloor.held(&clients[0]), 40, 1);
    try testing.expectEqual(0, pingfloor.held(&clients[1]));
    // and each goes by the moment, one after the other
    var last: c_int = 0;
    for (done[done_n - 100 .. done_n]) |d| {
        try testing.expect(last <= d.named + 3);
        last = d.named;
    }
    // back to a wait as short as they need once the slow one leaves
    clients[1].state = c.CS_FREE;
    const alone = play(1, .{.{ .ping = 20 }}, 12000);
    try expectClose(alone[0], 87, 4);
}

test "nobody waits longer than the limit, nor than shots go back" {
    for ([_][3]c_int{ .{ 120, 200, 120 }, .{ 200, 130, 130 }, .{ 900, 0, 200 }, .{ 900, 900, 200 }, .{ -5, 200, 0 } }) |setup| {
        start();
        limit.integer = setup[0];
        rewind.cvar.integer = setup[1];
        const old = play(2, .{ .{ .ping = 20 }, .{ .ping = 300 } }, 8000);
        try expectClose(old[1], 360, 1); // too slow: at once
        // (their pictures are held by 65, half of up to a ping of 150)
        try expectClose(old[0], @max(setup[2], 145), 5);
    }
}

test "to say that it was older gains nothing" {
    start();
    var old = play(2, .{ .{ .ping = 20, .lie = 40 }, .{ .ping = 100 } }, 8000);
    try expectClose(old[0], old[1], 4);
    start();
    old = play(2, .{ .{ .ping = 100, .lie = 500 }, .{ .ping = 100 } }, 8000);
    try expectClose(old[0], old[1], 4);
}

test "without a ping yet, or if the client hides it, a move waits the longest" {
    waiting();
    clients[2].state = c.CS_ACTIVE;
    var cmd = std.mem.zeroes(c.usercmd_t);
    cmd.serverTime = cast(c_int, @divTrunc(clock, 1000)) - 1000;
    try testing.expect(fairmode.take(&clients[2], &cmd));

    // now there is one, and the next move is taken for an earlier moment than
    // that: it still comes after it
    for (0..20) |_| {
        pingfloor.begin(&clients[2]);
        pingfloor.end();
        clients[2].netchan.outgoingSequence += 1;
        pingfloor.answer(&clients[2], clients[2].netchan.outgoingSequence - 1);
    }
    clock += 30_000;
    cmd.serverTime = cast(c_int, @divTrunc(clock, 1000)) - 60;
    try testing.expect(fairmode.take(&clients[2], &cmd));
    clock += 120_000;
    fairmode.run();
    try testing.expectEqual(0, clients[2].lastUsercmd.serverTime);
    done_n = 0;
    clock += 200_000;
    fairmode.run();
    var mine: usize = 0;
    for (done[0..done_n]) |d| mine += @intFromBool(d.player == 2);
    try testing.expectEqual(2, mine);
}

test "a connection with hiccups: nearly all of its moves are waited for" {
    start();
    const old = play(2, .{ .{ .ping = 20 }, .{ .ping = 60, .hiccup = 40 } }, 8000);
    // about 125 without; what is later than the ping and 80 isn't believed
    try expectClose(old[0], 152, 5);
    try expectClose(old[0], old[1], 3);
}

test "nobody waits for who only watches" {
    start();
    teams[1] = c.TEAM_SPECTATOR;
    const old = play(2, .{ .{ .ping = 20 }, .{ .ping = 200 } }, 8000);
    try expectClose(old[0], 87, 4);
    try testing.expectEqual(0, pingfloor.held(&clients[0]));
}

test "other frame rates of the server" {
    for ([_]c_int{ 10, 40, 125 }) |rate| {
        start();
        fps.cvar.integer = rate;
        const frame = @divTrunc(1000, rate);
        const old = play(2, .{ .{ .ping = 20, .draws = frame + 10 }, .{ .ping = 60, .draws = frame + 10, .lie = 0 } }, 8000);
        try expectClose(old[0], old[1], 2);
        start();
        fps.cvar.integer = rate;
        const liar = play(2, .{ .{ .ping = 20, .draws = frame + 10, .lie = 60 }, .{ .ping = 60, .draws = frame + 10 } }, 8000);
        try expectClose(liar[0], liar[1], 4);
    }
}

/// Lets 100 and 20 play until their moves wait
fn waiting() void {
    start();
    _ = play(2, .{ .{ .ping = 20 }, .{ .ping = 100 } }, 6000);
    done_n = 0;
}

fn move(cl: *c.client_t, more: c_int) c.usercmd_t {
    var cmd = std.mem.zeroes(c.usercmd_t);
    cmd.serverTime = fairmode.newest(cl) + more;
    return cmd;
}

test "who doesn't wait" {
    // off, not dedicated, before the level's first frame, bots, the host
    waiting();
    var cmd = move(&clients[0], 1);
    try testing.expect(fairmode.take(&clients[0], &cmd));
    for ([_]c_uint{ c.NA_BOT, c.NA_LOOPBACK }) |kind| {
        clients[2].netchan.remoteAddress.type = kind;
        try testing.expect(!fairmode.take(&clients[2], &cmd));
    }
    cmd.serverTime += 1;
    fairmode.reset();
    try testing.expect(!fairmode.take(&clients[0], &cmd));
    fairmode.frame();
    try testing.expect(fairmode.take(&clients[0], &cmd));
    cmd.serverTime += 1;
    mode.integer = 0;
    try testing.expect(!fairmode.take(&clients[0], &cmd));
    mode.integer = 1;
    dedicated.cvar.integer = 0;
    try testing.expect(!fairmode.take(&clients[0], &cmd));
    try testing.expectEqual(clients[0].lastUsercmd.serverTime, fairmode.newest(&clients[0]));
    // says so, once
    said = 0;
    mode.modified = c.qtrue;
    for (0..3) |_| fairmode.frame();
    try testing.expectEqual(1, said);
}

test "turned off, what waits is carried out" {
    waiting();
    const cmd = move(&clients[0], 1);
    try testing.expect(fairmode.take(&clients[0], &cmd));
    mode.integer = 0;
    fairmode.run();
    try testing.expectEqual(cmd.serverTime, clients[0].lastUsercmd.serverTime);
}

test "what waits is forgotten with another level, or if the player has gone" {
    for (0..4) |how| {
        waiting();
        const cmd = move(&clients[0], 1);
        try testing.expect(fairmode.take(&clients[0], &cmd));
        const slot = clients[0];
        switch (how) {
            0 => fairmode.reset(),
            1 => clients[0].state = c.CS_ZOMBIE,
            2 => clients[0].challenge += 1,
            else => clients[0].lastConnectTime += 1,
        }
        clock += 400_000;
        fairmode.run();
        for (done[0..done_n]) |d| try testing.expect(d.player != 0);
        try testing.expectEqual(slot.lastUsercmd.serverTime, clients[0].lastUsercmd.serverTime);
    }
}

test "a flood of moves fills only its own places" {
    waiting();
    var cmd = move(&clients[0], 1);
    for (0..5000) |_| {
        try testing.expect(fairmode.take(&clients[0], &cmd));
        cmd.serverTime += 1;
    }
    const other = move(&clients[1], 1);
    try testing.expect(fairmode.take(&clients[1], &other));
    clock += 400_000;
    fairmode.run();
    try testing.expectEqual(other.serverTime, clients[1].lastUsercmd.serverTime);
    // not one of them before its turn, and not more than there is room for
    try testing.expect(done_n < 300);
}

test "a line for each in the status" {
    waiting();
    fairmode.status();
    try testing.expectEqual(5, said);
    mode.integer = 0;
    fairmode.status();
    sv_running.cvar.integer = 0;
    fairmode.status();
    try testing.expectEqual(7, said);
}

test "the queue: in the order of the moments, when they are long enough ago" {
    var q: fair.Queue(u8, 2, 8) = .{};
    try testing.expect(q.add(.{ .player = 0, .moment = 100, .command = 'a' }));
    try testing.expect(q.add(.{ .player = 0, .moment = 108, .command = 'c' }));
    try testing.expect(q.add(.{ .player = 1, .moment = 104, .command = 'b' }));
    try testing.expectEqual(null, q.next(199, 100));
    try testing.expectEqual('a', q.next(200, 100).?.command);
    try testing.expectEqual(null, q.next(203, 100));
    try testing.expectEqual('b', q.next(210, 100).?.command);
    try testing.expectEqual('c', q.next(210, 100).?.command);
    try testing.expect(q.isEmpty());
    try testing.expectEqual(null, q.next(1000, 100));
}

test "the queue: the same moment goes by lot, but a player's own stay in order" {
    var firsts: usize = 0;
    var q: fair.Queue(usize, 2, 8) = .{};
    for (0..1000) |_| {
        for (0..2) |player| _ = q.add(.{ .player = player, .moment = 5, .command = 1 });
        firsts += @intFromBool(q.next(100, 50).?.player == 0);
        _ = q.next(100, 50);
        for (1..5) |i| _ = q.add(.{ .player = 0, .moment = 5, .command = i });
        for (1..5) |i| try testing.expectEqual(i, q.next(100, 50).?.command);
    }
    try testing.expect(420 < firsts and firsts < 580);
}

test "the queue: against a plain sort, over its end again and again" {
    var q: fair.Queue(usize, 3, 5) = .{};
    var random = std.Random.DefaultPrng.init(3);
    var here: [15][2]i64 = undefined; // moment, command
    var n: usize = 0;
    var counts: [3]usize = @splat(0);
    for (0..20000) |i| {
        if (random.random().boolean()) {
            const player = random.random().uintLessThan(usize, 3);
            // (all different, so that there is one order)
            const moment = cast(i64, i) * 3 + random.random().uintLessThan(u8, 60) * @as(i64, 3000);
            const room = counts[player] < 5;
            try testing.expectEqual(room, q.add(.{ .player = player, .moment = moment, .command = i * 3 + player }));
            if (!room) continue;
            here[n] = .{ moment, cast(i64, i * 3 + player) };
            n += 1;
            counts[player] += 1;
        } else {
            var min: usize = 0;
            for (0..n) |k| {
                if (here[k][0] < here[min][0]) min = k;
            }
            const item = q.next(1 << 40, 0);
            if (n == 0) {
                try testing.expectEqual(null, item);
                continue;
            }
            try testing.expectEqual(here[min][0], item.?.moment);
            try testing.expectEqual(here[min][1], cast(i64, item.?.command));
            counts[item.?.player] -= 1;
            n -= 1;
            here[min] = here[n];
        }
    }
}
