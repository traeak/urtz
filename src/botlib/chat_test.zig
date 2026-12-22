//! The bots' chat and elementary actions (chat.zig, action.zig) vs. the C
//! they replaced (code/botlib/be_ai_chat.c and be_ea.c, renamed ref_* in
//! test/botchat_ref_*.c).  The helpers both call (memory, variables, the
//! parser) are the Zig's, shared; the engine's memory, files and printing
//! are logged stubs (test/botai_ref.c, test/botchat_stubs.c).  A scenario
//! runs on the C and then on the Zig, with the same files, calls and rand():
//! what they return, print, say and write must be the same, byte for byte,
//! and nothing may be left allocated.
//!
//! Made-up synonyms, random strings, match templates, replies and chat lines
//! of few words, so that they meet (broken, cut short, too long, with escape
//! characters and bytes past 127), and messages of the same words, some as
//! long as there is room.  With BOT_CHAT_CORPUS=dir (a folder with botfiles/
//! in it, as the game's pk3s have it) the shipped files and each shipped
//! bot's chat lines, with messages from the words in them.
//!
//! BOT_CHAT_RUNS=n scenarios (2000), BOT_CHAT_SEED, BOT_CHAT_OPS (calls in a
//! scenario, 80), BOT_CHAT_ONLY=chat|action|corpus, BOT_CHAT_CONLY=1 only the
//! C (for AddressSanitizer), BOT_CHAT_DUMP=dir both logs of a difference,
//! BOT_AI_ECHO=1 the log as it goes.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
comptime {
    _ = @import("script.zig");
    _ = @import("precomp.zig");
    _ = @import("memory.zig");
    _ = @import("libvar.zig");
    _ = @import("log.zig");
    _ = @import("lstruct.zig");
    _ = @import("chat.zig");
    _ = @import("action.zig");
}

const gpa = std.testing.allocator;
const Rng = std.Random;

extern fn u_start() void;
extern fn u_log(fmt: [*:0]const u8, ...) void;
extern fn u_log_text(len: *usize) [*]const u8;
extern fn u_log_clear() void;
extern fn u_side(side: c_int) void;
extern fn u_blocks() c_long;
extern fn u_hunk_clear() void;
extern fn u_files_clear() void;
extern fn u_file_add(name: [*:0]const u8, data: [*]const u8, len: c_int) void;
extern fn u_folder(path: [*:0]const u8) void;
extern fn u_files_open() c_int;
extern fn u_live() void;
extern fn u_rand_top(n: c_int) void;
extern fn t_start(maxclients: c_int) void;
extern fn t_time(t: f32) void;

const Match = c.bot_match_t;
const MAX = c.MAX_MESSAGE_SIZE;

fn Side(comptime p: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) T {
            return @extern(T, .{ .name = p ++ name });
        }
    };
    const f = F.f;
    const s = [*c]u8;
    const v = [*c]f32;
    const i = c_int;
    return struct {
        const setup = f("BotSetupChatAI", *const fn () callconv(.c) i);
        const shutdown = f("BotShutdownChatAI", *const fn () callconv(.c) void);
        const alloc = f("BotAllocChatState", *const fn () callconv(.c) i);
        const free = f("BotFreeChatState", *const fn (i) callconv(.c) void);
        const queue = f("BotQueueConsoleMessage", *const fn (i, i, s) callconv(.c) void);
        const remove = f("BotRemoveConsoleMessage", *const fn (i, i) callconv(.c) void);
        const next = f("BotNextConsoleMessage", *const fn (i, *anyopaque) callconv(.c) i);
        const num = f("BotNumConsoleMessages", *const fn (i) callconv(.c) i);
        const initial = f("BotInitialChat", *const fn (i, s, i, s, s, s, s, s, s, s, s) callconv(.c) void);
        const numInitial = f("BotNumInitialChats", *const fn (i, s) callconv(.c) i);
        const reply = f("BotReplyChat", *const fn (i, s, i, i, s, s, s, s, s, s, s, s) callconv(.c) i);
        const length = f("BotChatLength", *const fn (i) callconv(.c) i);
        const enter = f("BotEnterChat", *const fn (i, i, i) callconv(.c) void);
        const get = f("BotGetChatMessage", *const fn (i, s, i) callconv(.c) void);
        const contains = f("StringContains", *const fn (s, s, i) callconv(.c) i);
        const findMatch = f("BotFindMatch", *const fn (s, *Match, c_ulong) callconv(.c) i);
        const matchVariable = f("BotMatchVariable", *const fn (*Match, i, s, i) callconv(.c) void);
        const unify = f("UnifyWhiteSpaces", *const fn (s) callconv(.c) void);
        const synonyms = f("BotReplaceSynonyms", *const fn (s, i, c_ulong) callconv(.c) void);
        const loadChat = f("BotLoadChatFile", *const fn (i, s, s) callconv(.c) i);
        const gender = f("BotSetChatGender", *const fn (i, i) callconv(.c) void);
        const name = f("BotSetChatName", *const fn (i, s, i) callconv(.c) void);

        const eaSetup = f("EA_Setup", *const fn () callconv(.c) i);
        const eaShutdown = f("EA_Shutdown", *const fn () callconv(.c) void);
        const say = f("EA_Say", *const fn (i, s) callconv(.c) void);
        const sayTeam = f("EA_SayTeam", *const fn (i, s) callconv(.c) void);
        const command = f("EA_Command", *const fn (i, s) callconv(.c) void);
        const action = f("EA_Action", *const fn (i, i) callconv(.c) void);
        const weapon = f("EA_SelectWeapon", *const fn (i, i) callconv(.c) void);
        const move = f("EA_Move", *const fn (i, v, f32) callconv(.c) void);
        const view = f("EA_View", *const fn (i, v) callconv(.c) void);
        const endRegular = f("EA_EndRegular", *const fn (i, f32) callconv(.c) void);
        const input = f("EA_GetInput", *const fn (i, f32, *c.bot_input_t) callconv(.c) void);
        const resetInput = f("EA_ResetInput", *const fn (i) callconv(.c) void);
        const Press = *const fn (i) callconv(.c) void;
        const presses = blk: {
            const all = [_][]const u8{ "Gesture", "Attack", "Talk", "Use", "Respawn", "Crouch", "Walk", "MoveUp", "MoveDown", "MoveForward", "MoveBack", "MoveLeft", "MoveRight", "Jump", "DelayedJump" };
            var fns: [all.len]Press = undefined;
            for (&fns, all) |*to, n| to.* = f("EA_" ++ n, Press);
            break :blk fns;
        };
    };
}
const C = Side("ref_");
const Z = Side("");

fn envNum(name: [*:0]const u8, default: usize) usize {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

fn wanted(kind: []const u8) bool {
    const only = std.c.getenv("BOT_CHAT_ONLY") orelse return true;
    return std.mem.eql(u8, std.mem.span(only), kind);
}

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt ++ "\n", args, 0) catch return;
    u_log("%s", s.ptr);
}

fn bits(f: f32) u32 {
    return @bitCast(f);
}

/// a name, made a C string in a buffer of its own (8 at a time)
fn cz(s: []const u8) [*c]u8 {
    const S = struct {
        var bufs: [8][512]u8 = undefined;
        var at: usize = 0;
    };
    const b = &S.bufs[S.at];
    S.at = (S.at + 1) % 8;
    const n = @min(s.len, b.len - 1);
    @memcpy(b[0..n], s[0..n]);
    b[n] = 0;
    return b;
}

fn setVar(name: []const u8, value: []const u8) void {
    c.LibVarSet(cz(name), cz(value));
}

var stats: struct { scenarios: usize = 0, lines: usize = 0 } = .{};

/// The scenario on the C, then on the Zig: the same log and no blocks left
fn both(label: []const u8, seed: u64, comptime scenario: anytype) !void {
    var logs: [2][]u8 = .{ &.{}, &.{} };
    var blocks: [2]c_long = .{ 0, 0 };
    var open: [2]c_int = .{ 0, 0 };
    const conly = std.c.getenv("BOT_CHAT_CONLY") != null;
    inline for (.{ C, Z }, 0..) |S, side| run: {
        if (side == 1 and conly) break :run;
        u_side(side);
        u_log_clear();
        c.srand(@truncate(seed));
        const before = u_blocks();
        var prng = std.Random.DefaultPrng.init(seed);
        scenario(S, prng.random());
        c.LibVarDeAllocAll();
        u_hunk_clear();
        u_files_clear();
        blocks[side] = u_blocks() - before;
        if (blocks[side] != 0) u_live();
        open[side] = u_files_open();
        var len: usize = 0;
        const got = u_log_text(&len);
        logs[side] = try gpa.dupe(u8, got[0..len]);
    }
    defer for (logs) |l| gpa.free(l);
    if (conly) {
        if (blocks[0] != 0 or open[0] != 0) {
            std.debug.print("{s} (seed {d}): blocks left by the C: {d}, files open {d}\n", .{ label, seed, blocks[0], open[0] });
            return error.Leak;
        }
        return;
    }
    stats.scenarios += 1;
    stats.lines += std.mem.count(u8, logs[0], "\n");
    if (!std.mem.eql(u8, logs[0], logs[1])) {
        var line: usize = 1;
        var i: usize = 0;
        while (i < @min(logs[0].len, logs[1].len) and logs[0][i] == logs[1][i]) : (i += 1) {
            if (logs[0][i] == '\n') line += 1;
        }
        const a0 = if (std.mem.lastIndexOfScalar(u8, logs[0][0..i], '\n')) |k| k + 1 else 0;
        const e0 = std.mem.indexOfScalarPos(u8, logs[0], i, '\n') orelse logs[0].len;
        const e1 = std.mem.indexOfScalarPos(u8, logs[1], i, '\n') orelse logs[1].len;
        std.debug.print("{s} (seed {d}): the sides differ at line {d}:\n  c:   {s}\n  zig: {s}\n", .{ label, seed, line, logs[0][a0..e0], logs[1][a0..e1] });
        if (std.c.getenv("BOT_CHAT_DUMP")) |dir| dump(std.mem.span(dir), logs);
        return error.Differ;
    }
    if (blocks[0] != blocks[1] or blocks[0] != 0 or open[0] != 0 or open[1] != 0) {
        std.debug.print("{s} (seed {d}): blocks left: c {d}, zig {d}; files open: c {d}, zig {d}\n", .{ label, seed, blocks[0], blocks[1], open[0], open[1] });
        return error.Differ;
    }
}

fn dump(dir: []const u8, logs: [2][]u8) void {
    for (logs, [_][]const u8{ "c.log", "zig.log" }) |l, name| {
        var path: [1024]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir, name }, 0) catch return;
        const fp = c.fopen(p.ptr, "wb") orelse return;
        _ = c.fwrite(l.ptr, 1, l.len, fp);
        _ = c.fclose(fp);
    }
}

// ---- made-up files ----

const Text = struct {
    buf: [1 << 18]u8 = undefined,
    len: usize = 0,
    fn add(t: *Text, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(t.buf[t.len..], fmt, args) catch return;
        t.len += s.len;
    }
    fn put(t: *Text, s: []const u8) void {
        const n = @min(s.len, t.buf.len - t.len);
        @memcpy(t.buf[t.len..][0..n], s[0..n]);
        t.len += n;
    }
    fn file(t: *Text, name: []const u8) void {
        u_file_add(cz(name), &t.buf, cast(c_int, t.len));
        t.len = 0;
    }
    /// the file, now and then cut short
    fn fileCut(t: *Text, r: Rng, name: []const u8) void {
        if (rare(r, 12) and 0 < t.len) t.len = r.uintLessThan(usize, t.len);
        t.file(name);
    }
};
var text: Text = .{};

/// now and then (one in n)
fn rare(r: Rng, n: u32) bool {
    return r.uintLessThan(u32, n) == 0;
}

fn pick(r: Rng, list: []const []const u8) []const u8 {
    return list[r.uintLessThan(usize, list.len)];
}

/// the words of everything
const words = [_][]const u8{ "a", "bot", "rl", "rocket launcher", "launcher", "gun", "big gun", "you", "hi", "kill", "Kill", "the", "mg", "chris", "no", "caf\xe9", "\xe9rl", "it's" };
const seps = [_][]const u8{ " ", " ", " ", " ", " ", "  ", ".", ", ", "!", "~", "~~", "?", " \t  ", "$", "\x7f", "=", "    " };
const randoms = [_][]const u8{ "weapon", "who", "empty", "taunt", "v", "long_name" };
const types = [_][]const u8{ "death", "Kill", "enter_game", "none", "a_type_of_thirty_two_characters_", "a_type_of_more_than_thirty_two_characters" };
const names = [_][]const u8{ "bot", "Chris", "", "a", "a bot", "raven_with_a_name_of_more_than_32_characters" };
const ESC = "\x01";

/// A string of the words: often a few, now and then as long as there is
/// room for, and past it.
fn phrase(r: Rng, buf: []u8) []const u8 {
    var n: usize = 0;
    const target: usize = switch (r.uintLessThan(u32, 14)) {
        0 => 0,
        1 => r.intRangeAtMost(usize, 100, 200),
        2 => r.intRangeAtMost(usize, 200, 300),
        else => r.intRangeAtMost(usize, 1, 30),
    };
    if (rare(r, 10)) add(buf, &n, pick(r, &seps));
    while (n < target) {
        add(buf, &n, pick(r, &words));
        if (rare(r, 60)) add(buf, &n, pick(r, &.{ ESC ++ "v8" ++ ESC, ESC ++ "v-5" ++ ESC, ESC ++ "v1" ++ ESC, ESC ++ "v4294967290" ++ ESC, ESC ++ "rwho" ++ ESC, ESC ++ "rnone" ++ ESC, ESC, ESC ++ "x", ESC ++ "v2", ESC ++ "r" }));
        if (n < target or rare(r, 4)) add(buf, &n, pick(r, &seps));
    }
    if (rare(r, 20)) add(buf, &n, "\n\n");
    return buf[0..n];
}
fn add(buf: []u8, n: *usize, s: []const u8) void {
    const k = @min(s.len, buf.len - n.*);
    @memcpy(buf[n.*..][0..k], s[0..k]);
    n.* += k;
}

/// a phrase in quotes, in a file (no line ends or backslashes in it)
fn quoted(t: *Text, r: Rng) void {
    var buf: [400]u8 = undefined;
    const s = phrase(r, &buf);
    for (buf[0..s.len]) |*ch| if (ch.* == '\n') {
        ch.* = ' ';
    };
    t.add("\"{s}\"", .{s});
}

/// a mistake in a file
fn slip(t: *Text, r: Rng) void {
    if (rare(r, 100)) t.put(pick(r, &.{ "}", "{", "(", ")", "[", "]", ",", ";", "=", " 7 ", " word ", " \"s\" ", " 1.5 ", " & ", "|" }));
}

/// strings, variables and random strings up to a ;
fn chatLine(t: *Text, r: Rng) void {
    const n: usize = if (rare(r, 30)) 40 else r.intRangeAtMost(usize, 1, 4);
    if (rare(r, 25)) {
        // near the end of the room
        const pad = r.intRangeAtMost(usize, 235, 256);
        t.put("\"");
        for (0..pad) |k| t.put(if (k % 9 == 8) " " else "x");
        t.put("\", ");
    }
    if (rare(r, 10)) t.put(pick(r, &.{ "0", "1", "taunt", "0, 1" })) else for (0..n) |k| {
        if (k != 0) t.put(", ");
        slip(t, r);
        switch (r.uintLessThan(u32, 6)) {
            0, 1 => if (rare(r, 40)) t.put(pick(r, &.{ "8", "9", "12", "4294967295", "18446744073709551615", "100000" })) else t.add("{d}", .{r.uintLessThan(u32, 4)}),
            2 => if (rare(r, 40)) t.put("a_random_string_with_quite_a_long_name_that_is_nowhere") else t.put(pick(r, &randoms)),
            else => quoted(t, r),
        }
    }
    t.put(";\n");
}

fn synonymsFile(t: *Text, r: Rng) void {
    var level: usize = 0;
    for (0..r.uintLessThan(usize, 8)) |_| {
        if (level == 0 or rare(r, 3)) {
            t.add("{d} {{\n", .{([_]c_ulong{ 1, 2, 3, 4, 1 << 31, 1 << 40 })[r.uintLessThan(usize, 6)]});
            level += 1;
        }
        slip(t, r);
        t.put("[");
        const n = if (rare(r, 60)) 1 else r.intRangeAtMost(usize, 2, 4);
        for (0..n) |k| {
            if (k != 0) t.put(", ");
            slip(t, r);
            t.add("(\"{s}\", {d})", .{ if (rare(r, 60)) "" else if (rare(r, 8)) pick(r, &.{ ", you", " gun", "!kill", " " }) else pick(r, &words), ([_]f32{ 1, 0.5, 0, 0.25, 3 })[r.uintLessThan(usize, 5)] });
        }
        t.put("]\n");
        if (rare(r, 3)) {
            t.put("}\n");
            level -= 1;
        }
    }
    if (rare(r, 60)) for (0..33) |_| {
        t.put("1 { ");
        level += 1;
    };
    if (rare(r, 30)) return;
    for (0..level) |_| t.put("}\n");
}

fn randomsFile(t: *Text, r: Rng) void {
    // one that holds itself: put in up to 10 times
    if (rare(r, 4)) t.put("loop = { loop; }\ntaunt = { loop, \" a\"; }\n");
    for (randoms) |name| {
        if (rare(r, 8)) continue;
        slip(t, r);
        t.add("{s} = {{\n", .{name});
        if (!std.mem.eql(u8, name, "empty")) for (0..r.intRangeAtMost(usize, 1, 4)) |_| chatLine(t, r);
        t.put("}\n");
    }
}

/// strings and variables, up to an end
fn pieces(t: *Text, r: Rng, end: []const u8) void {
    var variable = r.boolean();
    for (0..r.intRangeAtMost(usize, 1, 4)) |k| {
        if (k != 0) t.put(", ");
        slip(t, r);
        if (variable) {
            t.add("{d}", .{if (rare(r, 80)) 8 else r.uintLessThan(u32, 4)});
        } else {
            for (0..r.intRangeAtMost(usize, 1, 3)) |j| {
                if (j != 0) t.put("|");
                t.add("\"{s}\"", .{if (rare(r, 12)) "" else pick(r, &words)});
            }
        }
        variable = if (rare(r, 60)) variable else !variable;
    }
    t.put(end);
}

fn matchFile(t: *Text, r: Rng) void {
    for (0..r.uintLessThan(usize, 5)) |_| {
        slip(t, r);
        t.add("{d} {{\n", .{([_]c_ulong{ 1, 2, 4, 6, 1 << 31 })[r.uintLessThan(usize, 5)]});
        for (0..r.uintLessThan(usize, 5)) |_| {
            pieces(t, r, " = ");
            slip(t, r);
            t.add("({d}, {d});\n", .{ r.uintLessThan(u32, 9), r.uintLessThan(u32, 3) });
        }
        t.put("}\n");
    }
}

fn replyFile(t: *Text, r: Rng) void {
    for (0..r.uintLessThan(usize, 12)) |_| {
        slip(t, r);
        t.put("[");
        for (0..r.intRangeAtMost(usize, 1, 4)) |k| {
            if (k != 0 and !rare(r, 40)) t.put(", ");
            slip(t, r);
            if (rare(r, 5)) t.put(if (r.boolean()) "&" else "!");
            switch (r.uintLessThan(u32, 14)) {
                0 => t.put("name"),
                1 => t.put("female"),
                2 => t.put("male"),
                3 => t.put("it"),
                4, 5, 6, 7 => {
                    t.put("(");
                    pieces(t, r, ")");
                },
                8 => {
                    t.put(if (rare(r, 2)) "<\"a\", \"bot\", " else "<");
                    for (0..if (rare(r, 12)) @as(usize, 40) else r.intRangeAtMost(usize, 1, 3)) |j| {
                        if (j != 0) t.put(", ");
                        t.add("\"{s}\"", .{pick(r, &names)});
                    }
                    t.put(">");
                },
                else => t.add("\"{s}\"", .{pick(r, &words)}),
            }
        }
        t.add("] = {d}\n", .{([_]f32{ 1, 2, 5, 5.5, 5.25, 0, 7 })[r.uintLessThan(usize, 7)]});
        slip(t, r);
        t.put("{\n");
        slip(t, r);
        for (0..r.uintLessThan(usize, 4)) |_| chatLine(t, r);
        t.put("}\n");
    }
    if (rare(r, 30)) t.put("[(");
}

fn chatFile(t: *Text, r: Rng) void {
    for (names[0..2]) |name| {
        slip(t, r);
        t.add("chat \"{s}\"\n{{\n", .{name});
        for (types) |kind| {
            if (rare(r, 4)) continue;
            slip(t, r);
            t.add("type \"{s}\"\n{{\n", .{kind});
            for (0..r.uintLessThan(usize, 4)) |_| chatLine(t, r);
            t.put("}\n");
        }
        t.put("}\n");
    }
}

// ---- the calls ----

/// a string in a block of its own size, to see reads and writes outside it
fn exact(s: []const u8) [*c]u8 {
    return room(s, s.len + 1);
}
fn room(s: []const u8, size: usize) [*c]u8 {
    const p: [*]u8 = @ptrCast(std.c.malloc(size) orelse unreachable);
    @memset(p[0..size], 0x77);
    @memcpy(p[0..s.len], s);
    p[s.len] = 0;
    return p;
}
fn drop(p: anytype) void {
    std.c.free(@ptrCast(p));
}
fn hex(what: []const u8, bytes: []const u8) void {
    var h = std.hash.Wyhash.init(0);
    h.update(bytes);
    log("{s} {x}", .{ what, h.final() });
}
fn show(what: [*:0]const u8, s: [*c]const u8) void {
    u_log("%s \"%s\"\n", what, s);
}

const Vars = [8][*c]u8;
fn someVars(r: Rng, source: anytype) Vars {
    var vars: Vars = @splat(null);
    const n = if (rare(r, 5)) 8 else r.uintLessThan(usize, 5);
    for (vars[0..n]) |*v| {
        var buf: [400]u8 = undefined;
        if (!rare(r, 5)) v.* = exact(if (rare(r, 3)) source(r, &buf) else pick(r, &words));
    }
    return vars;
}
fn dropVars(vars: Vars) void {
    for (vars) |v| if (v != null) drop(v);
}

const contexts = [_]c_int{ 1, 2, 3, 4, 7, 0, -1, std.math.minInt(c_int) };
const NSTATES = 4;

fn anyHandle(r: Rng, handles: []const c_int) c_int {
    if (rare(r, 40)) return ([_]c_int{ 0, -1, 65, 64, 30 })[r.uintLessThan(usize, 5)];
    return handles[r.uintLessThan(usize, handles.len)];
}

fn said(comptime S: type, h: c_int) void {
    log("length {d}", .{S.length(h)});
}

/// calls on a chat set up, with files and chat names to load and phrases
/// from a source
fn calls(comptime S: type, r: Rng, ops: usize, files: []const []const u8, chats: []const []const u8, kinds: []const []const u8, source: anytype) void {
    var handles: [NSTATES]c_int = undefined;
    for (&handles) |*h| {
        h.* = S.alloc();
        log("state {d}", .{h.*});
        if (!rare(r, 4)) log("load {d}", .{S.loadChat(h.*, cz(pick(r, files)), cz(pick(r, chats)))});
        S.name(h.*, cz(pick(r, &names)), r.intRangeLessThan(c_int, 0, 8));
    }
    var now: f32 = 0;
    var match: Match = undefined;
    @memset(std.mem.asBytes(&match), 0x77);
    match.string[0] = 0;
    var buf: [400]u8 = undefined;
    for (0..ops) |_| {
        now += ([_]f32{ 0, 0, 1, 5, 20, 41 })[r.uintLessThan(usize, 6)];
        t_time(now);
        if (rare(r, 30)) u_rand_top(r.intRangeAtMost(c_int, 1, 4));
        // (or 0, below 0)
        if (rare(r, 30)) u_rand_top(-r.intRangeAtMost(c_int, 1, 4));
        const h = anyHandle(r, &handles);
        switch (r.uintLessThan(u32, 36)) {
            0, 1 => {
                for (0..if (rare(r, 5)) @as(usize, 7) else 1) |_| {
                    const s = exact(source(r, &buf));
                    defer drop(s);
                    S.queue(h, r.intRangeLessThan(c_int, 0, 4), s);
                }
            },
            2, 3 => {
                // (only the bytes before the pointers are the game's)
                const size = @offsetOf(c.bot_consolemessage_t, "prev");
                const cm: [*]align(8) u8 = @ptrCast(@alignCast(std.c.malloc(size) orelse unreachable));
                defer drop(cm);
                @memset(cm[0..size], 0x77);
                const n = S.next(h, cm);
                log("next {d}", .{n});
                hex("message", cm[0..size]);
                if (r.boolean()) S.remove(h, n);
            },
            4 => {
                // some, then from among them in any order
                const last = S.num(h);
                for (0..6) |_| S.queue(h, 5, cz(pick(r, &words)));
                log("messages {d}", .{last});
                var cm: c.bot_consolemessage_t = undefined;
                const first = S.next(h, &cm);
                for (0..8) |_| {
                    S.remove(h, first + r.intRangeLessThan(c_int, 0, 8));
                    log("next {d} of {d}", .{ S.next(h, &cm), S.num(h) });
                }
                // (numbered up to 8192)
                if (rare(r, 60)) for (0..8200) |_| {
                    S.queue(h, 6, cz("x"));
                    const n = S.next(h, &cm);
                    if (n < 3 or 8190 < n) log("next {d}", .{n});
                    S.remove(h, n);
                };
            },
            5 => log("messages {d}", .{S.num(h)}),
            6 => log("load {d}", .{S.loadChat(h, cz(pick(r, files)), cz(pick(r, chats)))}),
            7...14 => {
                const vars = someVars(r, source);
                defer dropVars(vars);
                S.initial(h, cz(pick(r, kinds)), contexts[r.uintLessThan(usize, contexts.len)], vars[0], vars[1], vars[2], vars[3], vars[4], vars[5], vars[6], vars[7]);
                said(S, h);
                if (r.boolean()) S.enter(h, 3, r.intRangeLessThan(c_int, 0, 4));
            },
            15 => {
                const k = pick(r, kinds);
                log("chats of {s}: {d}", .{ k, S.numInitial(h, cz(k)) });
            },
            16...23 => {
                const s = exact(source(r, &buf));
                defer drop(s);
                const vars = someVars(r, source);
                defer dropVars(vars);
                log("reply {d}", .{S.reply(h, s, contexts[r.uintLessThan(usize, contexts.len)], contexts[r.uintLessThan(usize, contexts.len)], vars[0], vars[1], vars[2], vars[3], vars[4], vars[5], vars[6], vars[7])});
                said(S, h);
            },
            24 => S.enter(h, r.intRangeLessThan(c_int, 0, 9), r.intRangeLessThan(c_int, 0, 4)),
            25 => {
                const size = ([_]c_int{ 0, 1, 2, 20, 256, 300, -1 })[r.uintLessThan(usize, 7)];
                const to = room("", 301);
                defer drop(to);
                S.get(h, to, size);
                hex("got", to[0..301]);
                show("got", to);
            },
            26 => {
                const s = exact(source(r, &buf));
                defer drop(s);
                const w = pick(r, &words);
                log("contains {d} {d}", .{ S.contains(s, cz(w), 0), S.contains(s, cz(w), 1) });
                if (rare(r, 5)) log("contains {d} {d}", .{ S.contains(null, s, 0), S.contains(s, null, 1) });
            },
            27, 28 => {
                const s = exact(source(r, &buf));
                defer drop(s);
                log("match {d}", .{S.findMatch(s, &match, ([_]c_ulong{ 1, 2, 3, 7, 0, 1 << 31, ~@as(c_ulong, 0) })[r.uintLessThan(usize, 7)])});
                hex("match", std.mem.asBytes(&match));
                log("type {d} {d}", .{ match.type, match.subtype });
            },
            29, 30 => {
                // (a match of the game's may hold anything)
                var m = match;
                const n = if (rare(r, 20)) ([_]c_int{ -1, 8, 100 })[r.uintLessThan(usize, 3)] else r.intRangeAtMost(c_int, 0, 7);
                if (rare(r, 3)) m.variables[r.uintLessThan(usize, 8)] = .{ .offset = @bitCast(r.int(u8)), .length = ([_]c_int{ -1, -2, 0, 5, 300, std.math.maxInt(c_int), std.math.minInt(c_int) })[r.uintLessThan(usize, 7)] };
                m.string[MAX - 1] = 0;
                const size = ([_]c_int{ 0, 1, 2, 20, 256, 300, -1 })[r.uintLessThan(usize, 7)];
                const to = room("", 301);
                defer drop(to);
                S.matchVariable(&m, n, to, size);
                hex("variable", to[0..301]);
            },
            31 => {
                const s = exact(source(r, &buf));
                defer drop(s);
                S.unify(s);
                show("unified", s);
            },
            32, 33 => {
                const s = source(r, &buf);
                const size = s.len + 1 + ([_]usize{ 0, 1, 5, 30, 200 })[r.uintLessThan(usize, 5)];
                const p = room(s, size);
                defer drop(p);
                S.synonyms(p, cast(c_int, size), ([_]c_ulong{ 1, 2, 3, 7, 0, ~@as(c_ulong, 0) })[r.uintLessThan(usize, 6)]);
                show("synonyms", p);
            },
            34 => {
                S.gender(h, r.intRangeLessThan(c_int, 0, 4));
                S.name(h, cz(pick(r, &names)), r.intRangeLessThan(c_int, 0, 8));
            },
            else => {
                if (rare(r, 3)) setVar("bot_reloadcharacters", if (r.boolean()) "1" else "0");
                if (rare(r, 3)) setVar("bot_testichat", if (r.boolean()) "1" else "0");
                if (rare(r, 3)) setVar("bot_testrchat", if (r.boolean()) "1" else "0");
                if (rare(r, 3)) {
                    const k = r.uintLessThan(usize, NSTATES);
                    S.free(handles[k]);
                    handles[k] = S.alloc();
                    log("state {d}", .{handles[k]});
                }
                if (rare(r, 10)) S.free(-3);
                if (rare(r, 10)) S.free(50);
            },
        }
    }
}

fn settings(r: Rng) void {
    if (rare(r, 3)) setVar("bot_reloadcharacters", "1");
    if (rare(r, 6)) setVar("bot_testichat", "1");
    if (rare(r, 6)) setVar("bot_testrchat", "1");
    c.bot_developer = @intFromBool(r.boolean());
}

fn chatScenario(comptime S: type, r: Rng) void {
    t_start(8);
    t_time(0);
    synonymsFile(&text, r);
    text.fileCut(r, "botfiles/syn.c");
    randomsFile(&text, r);
    text.fileCut(r, "botfiles/rnd.c");
    matchFile(&text, r);
    text.fileCut(r, "botfiles/match.c");
    replyFile(&text, r);
    text.fileCut(r, "botfiles/rchat.c");
    for ([_][]const u8{ "botfiles/a_t.c", "botfiles/b_t.c" }) |f| {
        chatFile(&text, r);
        text.fileCut(r, f);
    }
    settings(r);
    if (rare(r, 3)) setVar("max_messages", pick(r, &.{ "1", "2", "5", "0", "-3", "100000", "100000000" }));
    if (rare(r, 20)) setVar("nochat", "1");
    if (rare(r, 30)) setVar("rchatfile", "none.c");
    if (rare(r, 30)) setVar("synfile", "none.c");
    if (rare(r, 30)) setVar("rndfile", "none.c");
    if (rare(r, 30)) setVar("matchfile", "none.c");
    log("setup {d}", .{S.eaSetup() + S.setup()});
    if (rare(r, 25)) {
        // every state, and one more
        for (0..c.MAX_CLIENTS + 1) |_| log("state {d}", .{S.alloc()});
        if (r.boolean()) for (1..c.MAX_CLIENTS + 1) |h| S.free(cast(c_int, h));
    }
    if (rare(r, 25)) {
        // more chat files than are kept
        const h = S.alloc();
        var name: [64]u8 = undefined;
        for (0..c.MAX_CLIENTS + 2) |k| {
            text.add("chat \"c{d}\" {{ type \"death\" {{ \"a\"; }} }}", .{k});
            text.file("botfiles/many.c");
            log("load {d}", .{S.loadChat(h, cz("many.c"), cz(std.fmt.bufPrint(&name, "c{d}", .{k}) catch unreachable))});
        }
    }
    calls(S, r, envNum("BOT_CHAT_OPS", 80), &.{ "a_t.c", "b_t.c", "a_t.c", "none.c" }, &.{ "bot", "Chris", "chris", "nobody" }, &types, phrase);
    S.shutdown();
    if (rare(r, 5)) {
        // the messages went with the shutdown
        const h = S.alloc();
        S.queue(h, 1, cz("after"));
        log("messages {d}", .{S.num(h)});
        S.shutdown();
    }
    S.eaShutdown();
}

// ---- the elementary actions ----

fn actionScenario(comptime S: type, r: Rng) void {
    const max = r.intRangeAtMost(c_int, 1, 12);
    t_start(max);
    if (rare(r, 10)) S.presses[0](0); // before there are inputs
    log("setup {d}", .{S.eaSetup()});
    for (0..200) |_| {
        const client = if (rare(r, 30)) ([_]c_int{ -1, max, max + 5, std.math.minInt(c_int) })[r.uintLessThan(usize, 4)] else r.intRangeLessThan(c_int, 0, max);
        var v = [3]f32{ r.float(f32), r.float(f32) * -90, 7 };
        switch (r.uintLessThan(u32, 14)) {
            0...5 => S.presses[r.uintLessThan(usize, S.presses.len)](client),
            6 => S.move(client, &v, ([_]f32{ 0, 400, 401, -400, -401, 100.5, std.math.nan(f32) })[r.uintLessThan(usize, 7)]),
            7 => S.view(client, &v),
            8 => S.weapon(client, r.intRangeLessThan(c_int, 0, 20)),
            9 => S.action(client, r.int(c_int)),
            10 => S.resetInput(client),
            11 => {
                S.say(client, cz("hi %s"));
                S.sayTeam(client, cz("you"));
                S.command(client, cz("drop"));
            },
            12 => S.endRegular(client, 0.1),
            else => {},
        }
        var input: c.bot_input_t = undefined;
        @memset(std.mem.asBytes(&input), 0x77);
        S.input(client, r.float(f32), &input);
        hex("input", std.mem.asBytes(&input));
    }
    S.eaShutdown();
    S.presses[0](0);
}

// ---- the shipped files ----

/// what is in quotes in the shipped files: messages are made of it
var quotes: [20000][]const u8 = undefined;
var numQuotes: usize = 0;

fn fromQuotes(r: Rng, buf: []u8) []const u8 {
    var n: usize = 0;
    for (0..r.intRangeAtMost(usize, 1, 4)) |k| {
        if (k != 0) add(buf, &n, " ");
        add(buf, &n, if (rare(r, 3) or numQuotes == 0) pick(r, &words) else quotes[r.uintLessThan(usize, numQuotes)]);
    }
    return buf[0..n];
}

fn readFile(dir: []const u8, name: []const u8) ?[]u8 {
    var path: [1024]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "{s}/botfiles/{s}", .{ dir, name }, 0) catch return null;
    const fp = c.fopen(p.ptr, "rb") orelse return null;
    defer _ = c.fclose(fp);
    const data = gpa.alloc(u8, 1 << 20) catch return null;
    return gpa.realloc(data, c.fread(data.ptr, 1, data.len, fp)) catch null;
}

/// each string after a word in a file, or each string
fn strings(data: []const u8, after: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const from = if (after.len == 0) 0 else (std.mem.find(u8, line, after) orelse continue) + after.len;
        var parts = std.mem.splitScalar(u8, line[from..], '"');
        _ = parts.next();
        while (parts.next()) |s| {
            if (n == out.len) return n;
            if (s.len != 0) {
                out[n] = s;
                n += 1;
            }
            _ = parts.next() orelse break;
            if (after.len != 0) break;
        }
    }
    return n;
}

var corpusFile: []const u8 = "";
var corpusChats: [][]const u8 = &.{};
var corpusTypes: [][]const u8 = &.{};

fn corpusScenario(comptime S: type, r: Rng) void {
    t_start(8);
    t_time(0);
    settings(r);
    log("setup {d}", .{S.eaSetup() + S.setup()});
    // each type, then calls
    const h = S.alloc();
    log("load {d}", .{S.loadChat(h, cz(corpusFile), cz(corpusChats[0]))});
    for (corpusTypes) |kind| {
        log("{s}: {d}", .{ kind, S.numInitial(h, cz(kind)) });
        for (0..3) |_| {
            var buf: [400]u8 = undefined;
            const v = exact(fromQuotes(r, &buf));
            defer drop(v);
            S.initial(h, cz(kind), 1, v, cz("raven"), cz("ut4_casa"), cz("knife"), null, null, null, null);
            S.enter(h, 0, 0);
        }
    }
    calls(S, r, 200, &.{corpusFile}, corpusChats, corpusTypes, fromQuotes);
    S.shutdown();
    S.eaShutdown();
}

fn corpus(dir: []const u8, seed: u64) !void {
    var pathbuf: [1024]u8 = undefined;
    u_folder((std.fmt.bufPrintSentinel(&pathbuf, "{s}", .{dir}, 0) catch unreachable).ptr);
    defer u_folder("");
    var files: [2]?[]u8 = @splat(null);
    defer for (files) |f| if (f) |d| gpa.free(d);
    numQuotes = 0;
    for ([_][]const u8{ "rchat.c", "match.c" }, &files) |name, *f| {
        f.* = readFile(dir, name) orelse return error.NoCorpus;
        numQuotes += strings(f.*.?, "", quotes[numQuotes..]);
    }
    const list = readFile(dir, "chats.txt") orelse return error.NoCorpus;
    defer gpa.free(list);
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    var bots: usize = 0;
    while (lines.next()) |name| {
        const data = readFile(dir, name) orelse return error.NoCorpus;
        defer gpa.free(data);
        var chats: [8][]const u8 = undefined;
        var kinds: [256][]const u8 = undefined;
        corpusFile = name;
        corpusChats = chats[0..strings(data, "chat ", &chats)];
        corpusTypes = kinds[0..strings(data, "type ", &kinds)];
        if (corpusChats.len == 0 or corpusTypes.len == 0) {
            std.debug.print("{s}: no chats\n", .{name});
            return error.NoCorpus;
        }
        for (0..8) |k| try both(name, seed +% k, corpusScenario);
        bots += 1;
    }
    std.debug.print("corpus: {d} bots, {d} strings\n", .{ bots, numQuotes });
}

test "the bots' chat and elementary actions" {
    u_start();
    const runs = envNum("BOT_CHAT_RUNS", 2000);
    const seed0: u64 = envNum("BOT_CHAT_SEED", 1);
    if (wanted("chat")) for (0..runs) |i| try both("chat", seed0 *% 0x9e3779b97f4a7c15 +% i, chatScenario);
    if (wanted("action")) for (0..runs / 10) |i| try both("action", seed0 *% 0x9e3779b97f4a7c15 +% i, actionScenario);
    if (std.c.getenv("BOT_CHAT_CORPUS")) |dir| if (wanted("corpus")) try corpus(std.mem.span(dir), seed0);
    std.debug.print("chat: {d} scenarios the same, {d} lines\n", .{ stats.scenarios, stats.lines });
}
