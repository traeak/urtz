//! The bot library's fuzzy weights, weapon AI, genetic selection and
//! characters (weight.zig, weap.zig, gen.zig, character.zig) vs. the C they
//! replaced (code/botlib/be_ai_weight.c, be_ai_weap.c, be_ai_gen.c,
//! be_ai_char.c, renamed ref_* in test/botai_ref_*.c).  The helpers both
//! call (memory, variables, the parser, structures) are the Zig's, shared.
//! A scenario runs on the C and then on the Zig, with the same files, the
//! same calls and the same rand(): what they return, print, log, allocate
//! and give back must be the same, and nothing may be left allocated.
//!
//! Made-up weight files (switches, cases, balances, broken ones), weapon
//! configs and weights, rankings, and character files; and with
//! BOT_AI_CORPUS=dir (a folder with botfiles/ in it, as the game's pk3s
//! have it) each shipped bot's character at each skill, its weapon weights
//! and its item weights.
//!
//! BOT_AI_RUNS=n scenarios of each kind (200), BOT_AI_SEED, BOT_AI_OPS (calls
//! in a scenario, 60), BOT_AI_ONLY=weight|weap|gen|char|corpus,
//! BOT_AI_CONLY=1 only the C (for AddressSanitizer), BOT_AI_DUMP=dir both
//! logs of a difference, BOT_AI_ECHO=1 the log as it goes.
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
    _ = @import("weight.zig");
    _ = @import("weap.zig");
    _ = @import("gen.zig");
    _ = @import("character.zig");
}

const gpa = std.testing.allocator;
const Rng = std.Random;
const toInt = @import("weap.zig").toInt;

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

const WC = c.weightconfig_t;

fn Side(comptime p: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) T {
            return @extern(T, .{ .name = p ++ name });
        }
    };
    const f = F.f;
    const s = [*c]u8;
    return struct {
        const readWeightConfig = f("ReadWeightConfig", *const fn (s) callconv(.c) ?*WC);
        const freeWeightConfig = f("FreeWeightConfig", *const fn (*WC) callconv(.c) void);
        const findFuzzyWeight = f("FindFuzzyWeight", *const fn (*WC, s) callconv(.c) c_int);
        const fuzzyWeight = f("FuzzyWeight", *const fn ([*c]c_int, ?*WC, c_int) callconv(.c) f32);
        const fuzzyWeightUndecided = f("FuzzyWeightUndecided", *const fn ([*c]c_int, ?*WC, c_int) callconv(.c) f32);
        const evolve = f("EvolveWeightConfig", *const fn (*WC) callconv(.c) void);
        const scaleWeight = f("ScaleWeight", *const fn (*WC, s, f32) callconv(.c) void);
        const scaleRange = f("ScaleFuzzyBalanceRange", *const fn (*WC, f32) callconv(.c) void);
        const interbreed = f("InterbreedWeightConfigs", *const fn (*WC, *WC, *WC) callconv(.c) void);
        const shutdownWeights = f("BotShutdownWeights", *const fn () callconv(.c) void);

        const setupWeaponAI = f("BotSetupWeaponAI", *const fn () callconv(.c) c_int);
        const shutdownWeaponAI = f("BotShutdownWeaponAI", *const fn () callconv(.c) void);
        const allocWeaponState = f("BotAllocWeaponState", *const fn () callconv(.c) c_int);
        const freeWeaponState = f("BotFreeWeaponState", *const fn (c_int) callconv(.c) void);
        const loadWeaponWeights = f("BotLoadWeaponWeights", *const fn (c_int, s) callconv(.c) c_int);
        const getWeaponInfo = f("BotGetWeaponInfo", *const fn (c_int, c_int, *c.weaponinfo_t) callconv(.c) void);
        const chooseBest = f("BotChooseBestFightWeapon", *const fn (c_int, [*c]c_int) callconv(.c) c_int);
        const resetWeaponState = f("BotResetWeaponState", *const fn (c_int) callconv(.c) void);

        const genetic = f("GeneticParentsAndChildSelection", *const fn (c_int, [*c]f32, *c_int, *c_int, *c_int) callconv(.c) c_int);

        const loadCharacter = f("BotLoadCharacter", *const fn (s, f32) callconv(.c) c_int);
        const freeCharacter = f("BotFreeCharacter", *const fn (c_int) callconv(.c) void);
        const cFloat = f("Characteristic_Float", *const fn (c_int, c_int) callconv(.c) f32);
        const cBFloat = f("Characteristic_BFloat", *const fn (c_int, c_int, f32, f32) callconv(.c) f32);
        const cInteger = f("Characteristic_Integer", *const fn (c_int, c_int) callconv(.c) c_int);
        const cBInteger = f("Characteristic_BInteger", *const fn (c_int, c_int, c_int, c_int) callconv(.c) c_int);
        const cString = f("Characteristic_String", *const fn (c_int, c_int, s, c_int) callconv(.c) void);
        const shutdownCharacters = f("BotShutdownCharacters", *const fn () callconv(.c) void);
    };
}
const C = Side("ref_");
const Z = Side("");

fn envNum(name: [*:0]const u8, default: usize) usize {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 10) catch default;
}

fn wanted(kind: []const u8) bool {
    const only = std.c.getenv("BOT_AI_ONLY") orelse return true;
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

fn z(s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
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
fn both(label: []const u8, seed: u64, comptime body: anytype) !void {
    var logs: [2][]u8 = .{ &.{}, &.{} };
    var blocks: [2]c_long = .{ 0, 0 };
    var open: [2]c_int = .{ 0, 0 };
    const conly = std.c.getenv("BOT_AI_CONLY") != null;
    inline for (.{ C, Z }, 0..) |S, side| run: {
        if (side == 1 and conly) break :run;
        u_side(side);
        u_log_clear();
        c.srand(@truncate(seed));
        const before = u_blocks();
        var prng = std.Random.DefaultPrng.init(seed);
        body(S, prng.random());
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
        if (std.c.getenv("BOT_AI_DUMP")) |dir| dump(std.mem.span(dir), logs);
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
        if (rare(r, 8) and 0 < t.len) t.len = r.uintLessThan(usize, t.len);
        t.file(name);
    }
};
var text: Text = .{};

/// now and then (one in n)
fn rare(r: Rng, n: u32) bool {
    return r.uintLessThan(u32, n) == 0;
}

fn number(t: *Text, r: Rng) void {
    switch (r.uintLessThan(u32, 10)) {
        0...3 => t.add("{d}", .{r.uintLessThan(u32, 100)}),
        4...6 => t.add("{d}.{d}", .{ r.uintLessThan(u32, 50), r.uintLessThan(u32, 1000) }),
        7 => t.add("- {d}", .{r.uintLessThan(u32, 30)}),
        8 => t.add("0.{d}", .{r.uintLessThan(u32, 100000)}),
        else => if (rare(r, 4)) t.add("\"text\"", .{}) else if (rare(r, 2)) t.add("name", .{}) else t.add("{d}", .{r.int(u32)}),
    }
}

fn leaf(t: *Text, r: Rng) void {
    if (r.uintLessThan(u32, 3) == 0) {
        t.add("return balance(", .{});
        number(t, r);
        t.put(if (rare(r, 40)) " " else ", ");
        number(t, r);
        t.add(", ", .{});
        number(t, r);
        t.put(if (rare(r, 40)) ";" else ");");
    } else {
        t.add("return ", .{});
        number(t, r);
        t.put(if (rare(r, 40)) "" else ";");
    }
    t.add("\n", .{});
}

fn switchText(t: *Text, r: Rng, depth: u32) void {
    t.add("switch(", .{});
    if (rare(r, 40)) {
        t.add("{d}", .{if (r.boolean()) @as(u32, 256) else 1000});
    } else if (rare(r, 60)) {
        t.add("INDEX", .{});
    } else {
        t.add("{d}", .{r.uintLessThan(u32, 12)});
    }
    t.put(if (rare(r, 60)) "\n{\n" else ")\n{\n");
    const n = r.uintLessThan(u32, 5);
    var v: i64 = r.intRangeAtMost(i64, 0, 4);
    const dflt: ?u32 = if (rare(r, 7)) null else if (rare(r, 6)) r.uintLessThan(u32, n + 1) else n;
    for (0..n + 1) |k| {
        if (dflt != null and dflt.? == k) {
            t.add("default: ", .{});
            caseBody(t, r, depth);
            if (rare(r, 30)) {
                t.add("default: ", .{});
                caseBody(t, r, depth);
            }
        }
        if (k == n) break;
        if (rare(r, 50)) {
            t.add("cas ", .{});
        } else {
            t.add("case ", .{});
        }
        if (rare(r, 15)) {
            t.add("{d}", .{r.int(u32)});
        } else if (rare(r, 30)) {
            t.add("1.5", .{});
        } else {
            t.add("{d}", .{v});
        }
        v += if (rare(r, 8)) -3 else r.intRangeAtMost(i64, 0, 6);
        if (v < 0) v = 0;
        t.put(if (rare(r, 60)) " " else ": ");
        caseBody(t, r, depth);
    }
    t.put(if (rare(r, 80)) "\n" else "}\n");
}

fn caseBody(t: *Text, r: Rng, depth: u32) void {
    const braces = r.boolean();
    if (braces) t.add("{{ ", .{});
    if (depth < 3 and r.uintLessThan(u32, 4) == 0) {
        switchText(t, r, depth + 1);
    } else if (rare(r, 60)) {
        t.add("retur 1;\n", .{});
    } else {
        leaf(t, r);
    }
    if (braces) t.put(if (rare(r, 80)) "\n" else "}\n");
}

const weightNames = [_][]const u8{ "w0", "w1", "w2", "w3", "Gun", "Knife", "ammo", "w0" };

/// the number of weights in each file, or any (for configs to interbreed
/// that differ in their shape)
var sameCount: ?u32 = null;

fn weightFile(t: *Text, r: Rng, names: []const []const u8) void {
    if (rare(r, 10)) t.add("#define INDEX 3\n", .{});
    const n = sameCount orelse if (rare(r, 40)) 130 else r.uintLessThan(u32, 7);
    for (0..n) |k| {
        if (130 <= n) {
            t.add("weight \"many{d}\" return {d};\n", .{ k, k });
            continue;
        }
        if (rare(r, 60)) {
            t.add("wieght ", .{});
        } else {
            t.add("weight ", .{});
        }
        if (rare(r, 60)) {
            t.add("{s}\n", .{names[r.uintLessThan(usize, names.len)]});
        } else {
            t.add("\"{s}\"\n", .{names[r.uintLessThan(usize, names.len)]});
        }
        const braces = !rare(r, 4);
        if (braces) t.add("{{\n", .{});
        if (rare(r, 60)) {
            t.add("retur 1;\n", .{});
        } else if (r.uintLessThan(u32, 4) == 0) leaf(t, r) else switchText(t, r, 0);
        if (braces) t.put(if (rare(r, 80)) "\n" else "}\n");
    }
}

fn inventory(r: Rng, inv: *[256]c_int) void {
    const wide = rare(r, 4);
    for (inv) |*v| {
        v.* = if (rare(r, 40))
            switch (r.uintLessThan(u32, 5)) {
                0 => std.math.maxInt(c_int),
                1 => std.math.minInt(c_int),
                2 => 999999,
                3 => 1000000,
                else => r.int(c_int),
            }
        else if (wide) r.intRangeAtMost(c_int, -2, 40) else r.intRangeAtMost(c_int, 0, 12);
    }
}

fn dumpSeps(fs: ?*c.fuzzyseperator_t, depth: u32) void {
    var s = fs;
    while (s) |x| : (s = x.next) {
        log("{d} sep {d} {d} {d} {x} {x} {x}", .{ depth, x.index, x.value, x.type, bits(x.weight), bits(x.minweight), bits(x.maxweight) });
        if (x.child != null) dumpSeps(x.child, depth + 1);
    }
}

fn dumpConfig(wc: *WC) void {
    log("config {s}: {d} weights", .{ std.mem.sliceTo(&wc.filename, 0), wc.numweights });
    for (wc.weights[0..cast(usize, wc.numweights)]) |w| {
        log("weight {s}", .{std.mem.span(w.name)});
        dumpSeps(w.firstseperator, 0);
    }
}

// ---- weights ----

const Read = struct { wc: *WC, cached: bool };

fn reloading() bool {
    return c.LibVarGetValue(z("bot_reloadcharacters")) != 0;
}

fn weightBody(comptime S: type, r: Rng) void {
    setVar("bot_reloadcharacters", if (r.boolean()) "1" else "0");
    const nfiles = r.intRangeAtMost(u32, 1, 5);
    var name: [64]u8 = undefined;
    sameCount = if (rare(r, 3)) r.intRangeAtMost(u32, 1, 3) else null;
    defer sameCount = null;
    for (0..nfiles) |k| {
        weightFile(&text, r, &weightNames);
        text.fileCut(r, std.fmt.bufPrint(&name, "botfiles/w{d}.c", .{k}) catch unreachable);
    }
    var reads: [32]Read = undefined;
    var nreads: usize = 0;
    // now and then the list of kept configs filled
    if (rare(r, 25)) {
        setVar("bot_reloadcharacters", "0");
        for (0..130) |k| {
            text.add("weight \"x\" return {d};\n", .{k});
            text.file(std.fmt.bufPrint(&name, "botfiles/f{d}.c", .{k}) catch unreachable);
            const wc = S.readWeightConfig(cz(std.fmt.bufPrint(&name, "f{d}.c", .{k}) catch unreachable));
            log("read f{d}: {}", .{ k, wc != null });
        }
    }
    // now and then two of a shape that differs only inside a switch's case
    if (rare(r, 10)) {
        setVar("bot_reloadcharacters", "1");
        const shapes = [_][]const u8{
            "weight \"a\" switch(1) { case 1: switch(2) { case 1: return 1; default: return balance(1, 0, 2); } default: return balance(3, 1, 4); }\n",
            "weight \"a\" switch(1) { case 1: switch(2) { default: return balance(5, 0, 9); } default: return balance(7, 2, 8); }\n",
        };
        var two: [2]*WC = undefined;
        for (shapes, 0..) |s, k| {
            text.add("{s}", .{s});
            text.file(std.fmt.bufPrint(&name, "botfiles/i{d}.c", .{k}) catch unreachable);
            two[k] = S.readWeightConfig(cz(std.fmt.bufPrint(&name, "i{d}.c", .{k}) catch unreachable)).?;
        }
        S.interbreed(two[0], two[1], two[0]);
        S.interbreed(two[1], two[0], two[1]);
        dumpConfig(two[0]);
        dumpConfig(two[1]);
        for (two) |wc| S.freeWeightConfig(wc);
    }
    var inv: [256]c_int = undefined;
    for (0..envNum("BOT_AI_OPS", 60)) |_| {
        const pick: ?Read = if (nreads == 0) null else reads[r.uintLessThan(usize, nreads)];
        switch (r.uintLessThan(u32, 12)) {
            0, 1 => {
                const fname = if (rare(r, 8)) "none.c" else std.fmt.bufPrint(&name, "w{d}.c", .{r.uintLessThan(u32, nfiles)}) catch unreachable;
                const keep = !reloading();
                const wc = S.readWeightConfig(cz(fname)) orelse {
                    log("read {s}: none", .{fname});
                    continue;
                };
                log("read {s}", .{fname});
                dumpConfig(wc);
                if (nreads < reads.len) {
                    reads[nreads] = .{ .wc = wc, .cached = keep };
                    nreads += 1;
                } else if (!keep) {
                    S.freeWeightConfig(wc);
                }
            },
            2 => {
                const p = pick orelse continue;
                const n = weightNames[r.uintLessThan(usize, weightNames.len)];
                log("find {s}: {d}", .{ n, S.findFuzzyWeight(p.wc, cz(n)) });
            },
            3, 4, 5 => {
                const p = pick orelse continue;
                inventory(r, &inv);
                const wn: c_int = if (r.boolean())
                    S.findFuzzyWeight(p.wc, cz(weightNames[r.uintLessThan(usize, weightNames.len)]))
                else
                    r.intRangeAtMost(c_int, -2, p.wc.numweights + 1);
                if (r.boolean()) {
                    log("weight {d}: {x}", .{ wn, bits(S.fuzzyWeight(&inv, p.wc, wn)) });
                } else {
                    log("undecided {d}: {x}", .{ wn, bits(S.fuzzyWeightUndecided(&inv, p.wc, wn)) });
                }
            },
            6 => {
                const p = pick orelse continue;
                S.evolve(p.wc);
                dumpConfig(p.wc);
            },
            7 => {
                const p = pick orelse continue;
                const n = weightNames[r.uintLessThan(usize, weightNames.len)];
                const scale = r.float(f32) * 3 - 0.5;
                // (evolved first, a balance can go below 0)
                if (r.boolean()) S.evolve(p.wc);
                S.scaleWeight(p.wc, cz(n), scale);
                log("scale {s} {x}", .{ n, bits(scale) });
                dumpConfig(p.wc);
            },
            8 => {
                const p = pick orelse continue;
                const scale = r.float(f32) * 130 - 10;
                S.scaleRange(p.wc, scale);
                log("range {x}", .{bits(scale)});
                dumpConfig(p.wc);
            },
            9 => {
                if (nreads == 0) continue;
                const a = reads[r.uintLessThan(usize, nreads)].wc;
                const b = reads[r.uintLessThan(usize, nreads)].wc;
                const o = reads[r.uintLessThan(usize, nreads)].wc;
                S.interbreed(a, b, o);
                log("interbred", .{});
                dumpConfig(o);
            },
            10 => setVar("bot_reloadcharacters", if (r.boolean()) "1" else "0"),
            else => {
                if (nreads == 0) continue;
                const k = r.uintLessThan(usize, nreads);
                const p = reads[k];
                const freed = !p.cached;
                S.freeWeightConfig(p.wc);
                log("free", .{});
                if (freed) {
                    var j: usize = 0;
                    while (j < nreads) {
                        if (reads[j].wc == p.wc) {
                            reads[j] = reads[nreads - 1];
                            nreads -= 1;
                        } else j += 1;
                    }
                }
            },
        }
    }
    // the rest: those not kept freed, then the kept ones
    setVar("bot_reloadcharacters", "1");
    for (reads[0..nreads], 0..) |p, k| {
        if (p.cached) continue;
        const dup = for (reads[0..k]) |q| {
            if (q.wc == p.wc) break true;
        } else false;
        if (!dup) S.freeWeightConfig(p.wc);
    }
    S.shutdownWeights();
}

// ---- weapons ----

fn maxVar(r: Rng, name: []const u8) void {
    // (3000000000 is past an int: the lowest)
    const values = [_][]const u8{ "0", "-2", "3", "8", "32", "99999999", "abc", "16", "3000000000" };
    if (r.uintLessThan(u32, 3) == 0) return;
    setVar(name, values[r.uintLessThan(usize, values.len)]);
}

fn weaponFile(t: *Text, r: Rng) void {
    t.add("#define W 3\n", .{});
    const nproj = r.uintLessThan(u32, 7);
    for (0..nproj) |k| {
        t.add("projectileinfo\n{{\n\tname \"p{d}\"\n", .{k});
        if (r.boolean()) t.add("\tdamage {d}\n", .{r.uintLessThan(u32, 200)});
        if (r.boolean()) t.add("\tgravity {d}.{d}\n", .{ r.uintLessThan(u32, 2), r.uintLessThan(u32, 100) });
        if (r.boolean()) t.add("\tdamagetype {d}\n", .{r.uintLessThan(u32, 16)});
        if (r.boolean()) t.add("\tradius {d}\n", .{r.uintLessThan(u32, 300)});
        if (rare(r, 30)) t.add("\tbogus 1\n", .{});
        t.add("}}\n", .{});
    }
    if (rare(r, 30)) t.add("thing {{ }}\n", .{});
    const nweap = r.uintLessThan(u32, 9);
    for (0..nweap) |k| {
        t.add("weaponinfo\n{{\n", .{});
        if (!rare(r, 30)) t.add("\tname \"W{d}\"\n", .{k});
        const num: i64 = if (rare(r, 30)) -1 else if (rare(r, 20)) 40 else if (rare(r, 10)) 0 else r.intRangeAtMost(i64, 1, 12);
        if (num < 0) t.add("\tnumber - 1\n", .{}) else t.add("\tnumber {d}\n", .{num});
        if (!rare(r, 30)) t.add("\tprojectile \"p{d}\"\n", .{if (rare(r, 20)) 99 else r.uintLessThan(u32, @max(nproj, 1))});
        if (r.boolean()) t.add("\tspeed {d}\n", .{r.uintLessThan(u32, 3000)});
        if (r.boolean()) t.add("\trecoil {{{d}, {d}, {d}}}\n", .{ r.uintLessThan(u32, 9), r.uintLessThan(u32, 9), r.uintLessThan(u32, 9) });
        if (r.boolean()) t.add("\thspread {d}.5\n", .{r.uintLessThan(u32, 9)});
        if (r.boolean()) t.add("\tlevel W\n", .{});
        if (rare(r, 30)) t.add("\tspeed \"fast\"\n", .{});
        t.add("}}\n", .{});
    }
}

const weaponWeightNames = [_][]const u8{ "W0", "W1", "W2", "W3", "W4", "W5", "W6", "W7", "Gun" };

fn weapBody(comptime S: type, r: Rng) void {
    setVar("bot_reloadcharacters", if (r.boolean()) "1" else "0");
    maxVar(r, "max_weaponinfo");
    maxVar(r, "max_projectileinfo");
    var name: [128]u8 = undefined;
    weaponFile(&text, r);
    switch (r.uintLessThan(u32, 8)) {
        0 => {},
        1 => {
            // a name past MAX_PATH: the file is the one cut to it
            const long = "w" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ ".c";
            setVar("weaponconfig", long);
            text.file("botfiles/" ++ long[0 .. c.MAX_QPATH - 1]);
        },
        else => {
            setVar("weaponconfig", "wcfg.c");
            text.fileCut(r, "botfiles/wcfg.c");
        },
    }
    text.len = 0;
    for (0..3) |k| {
        weightFile(&text, r, &weaponWeightNames);
        text.fileCut(r, std.fmt.bufPrint(&name, "botfiles/ww{d}.c", .{k}) catch unreachable);
    }
    // and one that reads: a weight for each weapon
    for (weaponWeightNames, 0..) |n, k| {
        text.add("weight \"{s}\"\n{{\nswitch({d})\n{{\ncase {d}: return {d};\ncase {d}: return {d}.{d};\ndefault: return balance({d}, {d}, {d});\n}}\n}}\n", .{
            n,                           k,                            r.uintLessThan(u32, 3),  r.uintLessThan(u32, 90) + 1,
            r.intRangeAtMost(u32, 3, 6), r.uintLessThan(u32, 90),      r.uintLessThan(u32, 10), r.uintLessThan(u32, 50) + 20,
            r.uintLessThan(u32, 20),     r.uintLessThan(u32, 30) + 70,
        });
    }
    text.file("botfiles/ww3.c");
    // now and then: weights loaded with no weapon config (no index), chosen
    // with; then loaded again where the file is missing (what was freed
    // kept in the C), and the state freed
    var early: c_int = 0;
    if (rare(r, 6)) {
        early = S.allocWeaponState();
        log("early weights: {d}", .{S.loadWeaponWeights(early, z("ww3.c"))});
    }
    // now and then no projectiles kept after the weapons, and the number one
    // past the last asked for
    const onePast = rare(r, 6);
    if (onePast) {
        setVar("max_projectileinfo", "0");
        setVar("max_weaponinfo", "4");
        text.file("botfiles/wcfg.c");
        setVar("weaponconfig", "wcfg.c");
    }
    if (!rare(r, 8)) log("setup: {d}", .{S.setupWeaponAI()});
    if (onePast) {
        const h = S.allocWeaponState();
        var wi: c.weaponinfo_t = undefined;
        @memset(std.mem.asBytes(&wi), 0xCC);
        S.getWeaponInfo(h, 4, &wi);
        log("one past: {x}", .{std.hash.Wyhash.hash(0, std.mem.asBytes(&wi))});
        S.freeWeaponState(h);
    }
    if (early != 0) {
        var inv0: [256]c_int = @splat(1);
        log("early best: {d}", .{S.chooseBest(early, &inv0)});
    }
    // now and then good weights, then a file that's missing, then the state
    // freed (what the C freed it kept)
    if (rare(r, 5)) {
        const h = S.allocWeaponState();
        log("good weights: {d}", .{S.loadWeaponWeights(h, z("ww3.c"))});
        log("then none: {d}", .{S.loadWeaponWeights(h, z("none.c"))});
        S.freeWeaponState(h);
    }
    var handles: [80]c_int = undefined;
    var nh: usize = 0;
    var inv: [256]c_int = undefined;
    for (0..envNum("BOT_AI_OPS", 60)) |_| {
        const h: c_int = if (nh == 0 or rare(r, 10)) r.intRangeAtMost(c_int, -1, 66) else handles[r.uintLessThan(usize, nh)];
        switch (r.uintLessThan(u32, 9)) {
            0 => {
                const n: usize = if (rare(r, 15)) 70 else 1;
                for (0..n) |_| {
                    const a = S.allocWeaponState();
                    log("alloc: {d}", .{a});
                    if (a != 0 and nh < handles.len) {
                        handles[nh] = a;
                        nh += 1;
                    }
                }
            },
            1 => {
                S.freeWeaponState(h);
                log("freed {d}", .{h});
            },
            2, 3 => {
                const f = if (rare(r, 8)) "none.c" else std.fmt.bufPrint(&name, "ww{d}.c", .{r.uintLessThan(u32, 5) % 4}) catch unreachable;
                log("weights {d} {s}: {d}", .{ h, f, S.loadWeaponWeights(h, cz(f)) });
            },
            4, 5 => {
                inventory(r, &inv);
                log("best {d}: {d}", .{ h, S.chooseBest(h, &inv) });
            },
            6 => {
                var wi: c.weaponinfo_t = undefined;
                @memset(std.mem.asBytes(&wi), 0xCC);
                const n = if (rare(r, 4)) toInt(c.LibVarValue(z("max_weaponinfo"), z("32"))) else r.intRangeAtMost(c_int, -1, 40);
                S.getWeaponInfo(h, n, &wi);
                log("info {d} {d}: {x}", .{ h, n, std.hash.Wyhash.hash(0, std.mem.asBytes(&wi)) });
            },
            7 => {
                S.resetWeaponState(h);
                log("reset {d}", .{h});
            },
            else => setVar("bot_reloadcharacters", if (r.boolean()) "1" else "0"),
        }
    }
    setVar("bot_reloadcharacters", "1");
    S.shutdownWeaponAI();
    S.shutdownWeights();
}

// ---- genetic selection ----

fn genBody(comptime S: type, r: Rng) void {
    var ranks: [300]f32 = undefined;
    // now and then rankings of 0 (no weighted choice: the random one) with
    // random() at 1, for every bot there can be
    if (rare(r, 4)) {
        @memset(&ranks, 0);
        const n: c_int = if (r.boolean()) 256 else r.intRangeAtMost(c_int, 3, 12);
        var p1: c_int = -7;
        var p2: c_int = -7;
        var child: c_int = -7;
        u_rand_top(3);
        const ok = S.genetic(n, &ranks, &p1, &p2, &child);
        log("genetic at the top {d}: {d} {d} {d} {d}", .{ n, ok, p1, p2, child });
    }
    for (0..envNum("BOT_AI_OPS", 60)) |_| {
        const n: c_int = if (rare(r, 10)) r.intRangeAtMost(c_int, -3, 300) else r.intRangeAtMost(c_int, 0, 12);
        const special = rare(r, 5);
        for (&ranks) |*x| {
            x.* = switch (r.uintLessThan(u32, if (special) 10 else 6)) {
                0 => -1,
                1 => 0,
                2, 3 => r.float(f32) * 10,
                4 => cast(f32, r.uintLessThan(u32, 20)),
                5 => -r.float(f32),
                6 => 1e30,
                7 => std.math.inf(f32),
                8 => std.math.nan(f32),
                else => 1e-30,
            };
        }
        var p1: c_int = -7;
        var p2: c_int = -7;
        var child: c_int = -7;
        const ok = S.genetic(n, &ranks, &p1, &p2, &child);
        log("genetic {d}: {d} {d} {d} {d}", .{ n, ok, p1, p2, child });
    }
}

// ---- characters ----

fn characterFile(t: *Text, r: Rng) void {
    if (rare(r, 10)) t.add("#define NAME 0\n", .{});
    const skills = [_]u32{ 1, 2, 3, 4, 5, 7, 0, 4 };
    const n = r.uintLessThan(u32, 5);
    for (0..n) |_| {
        if (rare(r, 60)) t.add("skil 1 {{ }}\n", .{});
        if (rare(r, 60)) {
            t.add("skill x {{ }}\n", .{});
        } else {
            t.add("skill {d}\n", .{skills[r.uintLessThan(usize, skills.len)]});
        }
        t.put(if (rare(r, 60)) "(\n" else "{\n");
        const m = r.uintLessThan(u32, 14);
        for (0..m) |_| {
            switch (r.uintLessThan(u32, 60)) {
                0 => t.add("\t80", .{}),
                1 => t.add("\t79", .{}),
                2 => t.add("\t81", .{}),
                3 => t.add("\t- 1", .{}),
                4 => t.add("\t1.5", .{}),
                5 => t.add("\tNAME", .{}),
                6 => t.add("\t{{ 1 }}", .{}),
                else => t.add("\t{d}", .{r.uintLessThan(u32, 14)}),
            }
            switch (r.uintLessThan(u32, 40)) {
                0 => t.add(" name\n", .{}),
                1 => t.add(" {{\n", .{}),
                2...14 => t.add(" \"s{d}\"\n", .{r.uintLessThan(u32, 100)}),
                15...27 => t.add(" {d}\n", .{r.uintLessThan(u32, 1000)}),
                else => t.add(" {d}.{d}\n", .{ r.uintLessThan(u32, 10), r.uintLessThan(u32, 1000) }),
            }
        }
        if (!rare(r, 60)) t.add("}}\n", .{});
    }
}

fn charBody(comptime S: type, r: Rng) void {
    setVar("bot_reloadcharacters", if (r.boolean()) "1" else "0");
    var name: [64]u8 = undefined;
    for (0..4) |k| {
        characterFile(&text, r);
        text.fileCut(r, std.fmt.bufPrint(&name, "botfiles/bots/c{d}_c.c", .{k}) catch unreachable);
    }
    if (!rare(r, 5)) {
        characterFile(&text, r);
        text.fileCut(r, "botfiles/bots/default_c.c");
    }
    // (near the kept skills too: 3.95 and 4.05 are 0.05 from 4)
    const skills = [_]f32{ -1, 0.5, 1, 1.5, 2, 2.5, 3, 3.5, 3.99, 4, 4.25, 4.5, 5, 6, std.math.nan(f32), 2, 1, 4, 5, 3.95, 4.05, 2.005, 1.995 };
    var handles: [80]c_int = undefined;
    var nh: usize = 0;
    var buf: [80]u8 = undefined;
    for (0..envNum("BOT_AI_OPS", 60)) |_| {
        const h: c_int = if (nh == 0 or rare(r, 10)) r.intRangeAtMost(c_int, -1, 66) else handles[r.uintLessThan(usize, nh)];
        const index: c_int = if (rare(r, 8)) r.intRangeAtMost(c_int, -2, 82) else r.intRangeAtMost(c_int, 0, 14);
        switch (r.uintLessThan(u32, 10)) {
            0, 1 => {
                const n: usize = if (rare(r, 15)) 30 else 1;
                for (0..n) |_| {
                    const f = switch (r.uintLessThan(u32, 8)) {
                        0 => "bots/none_c.c",
                        1 => "bots/default_c.c",
                        else => std.fmt.bufPrint(&name, "bots/c{d}_c.c", .{r.uintLessThan(u32, 4)}) catch unreachable,
                    };
                    const skill = skills[r.uintLessThan(usize, skills.len)];
                    const a = S.loadCharacter(cz(f), skill);
                    log("load {s} {x}: {d}", .{ f, bits(skill), a });
                    if (a != 0 and nh < handles.len) {
                        handles[nh] = a;
                        nh += 1;
                    }
                }
            },
            2 => log("float {d} {d}: {x}", .{ h, index, bits(S.cFloat(h, index)) }),
            3 => {
                const lo = r.float(f32) * 600 - 100;
                const hi = r.float(f32) * 600 - 100;
                log("bfloat {d} {d}: {x}", .{ h, index, bits(S.cBFloat(h, index, lo, hi)) });
            },
            4 => log("integer {d} {d}: {d}", .{ h, index, S.cInteger(h, index) }),
            5 => {
                const lo = r.intRangeAtMost(c_int, -10, 600);
                const hi = r.intRangeAtMost(c_int, -10, 600);
                log("binteger {d} {d}: {d}", .{ h, index, S.cBInteger(h, index, lo, hi) });
            },
            6 => {
                @memset(&buf, 'x');
                buf[79] = 0;
                const sizes = [_]c_int{ 0, -1, 1, 2, 4, 79 };
                const size = sizes[r.uintLessThan(usize, sizes.len)];
                S.cString(h, index, &buf, size);
                log("string {d} {d} {d}: {s}", .{ h, index, size, std.mem.sliceTo(&buf, 0) });
            },
            7 => {
                S.freeCharacter(h);
                log("freed {d}", .{h});
            },
            else => setVar("bot_reloadcharacters", if (r.boolean()) "1" else "0"),
        }
    }
    S.shutdownCharacters();
}

// ---- the shipped bots ----

var corpusNames: [256][64]u8 = undefined;
var corpusCount: usize = 0;
var corpusAt: usize = 0;

/// The next name in a directory.  (On Linux through readdir64: std.c's
/// dirent is the 64-bit one, which a 32-bit glibc's readdir doesn't give.)
fn readDir(d: *std.c.DIR) ?[*:0]const u8 {
    if (@import("builtin").os.tag == .linux) {
        const Dirent64 = extern struct { ino: u64, off: i64, reclen: u16, type: u8, name: [256]u8 };
        const ext = struct {
            extern fn readdir64(d: *std.c.DIR) ?*Dirent64;
        };
        const e = ext.readdir64(d) orelse return null;
        return @ptrCast(&e.name);
    }
    const e = std.c.readdir(d) orelse return null;
    return @ptrCast(&e.name);
}

/// the bots of the corpus: the names before _c.c in botfiles/bots
fn listCorpus(dir: []const u8) void {
    var path: [1024]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "{s}/botfiles/bots", .{dir}, 0) catch return;
    const d = std.c.opendir(p.ptr) orelse return;
    defer _ = std.c.closedir(d);
    while (readDir(d)) |e| {
        const n = std.mem.span(e);
        if (!std.mem.endsWith(u8, n, "_c.c") or 60 < n.len or corpusCount == corpusNames.len) continue;
        @memset(&corpusNames[corpusCount], 0);
        @memcpy(corpusNames[corpusCount][0 .. n.len - 4], n[0 .. n.len - 4]);
        corpusCount += 1;
    }
    std.mem.sortUnstable([64]u8, corpusNames[0..corpusCount], {}, struct {
        fn less(_: void, a: [64]u8, b: [64]u8) bool {
            return std.mem.order(u8, &a, &b) == .lt;
        }
    }.less);
}

fn corpusBody(comptime S: type, r: Rng) void {
    const bot = std.mem.sliceTo(&corpusNames[corpusAt], 0);
    setVar("bot_reloadcharacters", "0");
    setVar("weaponconfig", "weapons.c");
    log("setup: {d}", .{S.setupWeaponAI()});
    var name: [128]u8 = undefined;
    var buf: [256]u8 = undefined;
    const skills = [_]f32{ 1, 1.5, 2, 2.5, 3, 3.5, 4, 4.5, 5 };
    for (skills) |skill| {
        const h = S.loadCharacter(cz(std.fmt.bufPrint(&name, "bots/{s}_c.c", .{bot}) catch unreachable), skill);
        log("{s} {x}: {d}", .{ bot, bits(skill), h });
        if (h == 0) continue;
        for (0..81) |i| {
            const index: c_int = cast(c_int, i);
            @memset(&buf, 0);
            S.cString(h, index, &buf, buf.len);
            log("{d}: {x} {d} {s}", .{ i, bits(S.cFloat(h, index)), S.cInteger(h, index), std.mem.sliceTo(&buf, 0) });
        }
    }
    var inv: [256]c_int = undefined;
    const ws = S.allocWeaponState();
    log("weights: {d}", .{S.loadWeaponWeights(ws, cz(std.fmt.bufPrint(&name, "bots/{s}_w.c", .{bot}) catch unreachable))});
    for (0..40) |_| {
        for (&inv) |*v| v.* = if (r.boolean()) 0 else r.intRangeAtMost(c_int, 0, 200);
        log("best: {d}", .{S.chooseBest(ws, &inv)});
    }
    S.freeWeaponState(ws);
    for ([_][]const u8{ "_i.c", "_w.c" }) |kind| {
        const wc = S.readWeightConfig(cz(std.fmt.bufPrint(&name, "bots/{s}{s}", .{ bot, kind }) catch unreachable)) orelse {
            log("no {s}", .{kind});
            continue;
        };
        dumpConfig(wc);
        for (0..10) |_| {
            for (&inv) |*v| v.* = if (r.boolean()) 0 else r.intRangeAtMost(c_int, 0, 300);
            for (0..cast(usize, wc.numweights)) |k| {
                const wn: c_int = cast(c_int, k);
                log("{d}: {x} {x}", .{ k, bits(S.fuzzyWeight(&inv, wc, wn)), bits(S.fuzzyWeightUndecided(&inv, wc, wn)) });
            }
        }
    }
    S.shutdownCharacters();
    S.shutdownWeaponAI();
    S.shutdownWeights();
}

test "the bot library's weights, weapons, genetic selection and characters" {
    u_start();
    const runs = envNum("BOT_AI_RUNS", 200);
    const seed0: u64 = envNum("BOT_AI_SEED", 1);
    for (0..runs) |i| {
        const seed = seed0 *% 0x9e3779b97f4a7c15 +% i;
        if (wanted("weight")) try both("weight", seed, weightBody);
        if (wanted("weap")) try both("weap", seed, weapBody);
        if (wanted("gen")) try both("gen", seed, genBody);
        if (wanted("char")) try both("char", seed, charBody);
    }
    if (std.c.getenv("BOT_AI_CORPUS")) |dir| {
        if (wanted("corpus")) {
            listCorpus(std.mem.span(dir));
            u_folder(dir);
            for (0..corpusCount) |k| {
                corpusAt = k;
                try both(std.mem.sliceTo(&corpusNames[k], 0), seed0 +% k, corpusBody);
            }
            u_folder("");
            std.debug.print("{d} shipped bots\n", .{corpusCount});
        }
    }
    std.debug.print("weights, weapons, genetic, characters: {d} scenarios the same, {d} lines\n", .{ stats.scenarios, stats.lines });
}
