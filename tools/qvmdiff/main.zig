//! Phase 3b: differential replay harness.
//!
//! Runs the *native* qagame module through the same grey-box engine shim the
//! QVM oracle was recorded with, then diffs the two trap-call sequences.  The
//! native module is a partial port, so the diff is the porting TODO: traps the
//! oracle fired that the native side never calls (missing logic), traps the
//! native side calls that the oracle didn't (extra/wrong), and the first
//! positional divergence.
//!
//!   zig build qvmdiff -- [oracle.jsonl] [native.jsonl] [map]
//!
//! The oracle is produced by `zig build qvmrec -- <qvm> oracle.jsonl boot <map>`.
//! This tool produces native.jsonl by driving qagame_native.vmMain through
//! qvm_engine.dllSyscall, then prints the diff.

const std = @import("std");
const qvm_engine = @import("qvm_engine");
const native = @import("qagame_native");
const Engine = qvm_engine.Engine;
const Recorder = qvm_engine.Recorder;
const Vm = @import("vm_harness").types.Vm;

// Game command numbers (g_public.h / native GameCommand).
const GAME_INIT: c_int = 0;
const GAME_SHUTDOWN: c_int = 1;
const GAME_CLIENT_CONNECT: c_int = 2;
const GAME_CLIENT_BEGIN: c_int = 3;
const GAME_CLIENT_USERINFO_CHANGED: c_int = 4;
const GAME_CLIENT_COMMAND: c_int = 6;
const GAME_CLIENT_THINK: c_int = 7;
const GAME_RUN_FRAME: c_int = 8;
const GAME_CONSOLE_COMMAND: c_int = 9;

/// Traps the QVM routes through the engine for libc / floating-point
/// consistency across platforms (the bytecode can't safely do these
/// inline).  A compiled native module does them with the platform's own
/// memcpy / @sin / @sqrt, so these never appear as traps on the native
/// side.  They are implementation noise, not porting TODOs, so the
/// differential reports them separately from the logic gap.
fn isStructuralTrap(name: []const u8) bool {
    const structural = [_][]const u8{
        "TRAP_MEMCPY",       "TRAP_MEMSET",              "TRAP_STRNCPY",
        "TRAP_RNGDRAW",
        "TRAP_SIN",          "TRAP_COS",                 "TRAP_ATAN2",
        "TRAP_SQRT",         "TRAP_FLOOR",               "TRAP_CEIL",
        "TRAP_ANGLEVECTORS", "TRAP_PERPENDICULARVECTOR", "TRAP_MATRIXMULTIPLY",
    };
    for (structural) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

fn callName(c: c_int) []const u8 {
    return switch (c) {
        0 => "GAME_INIT",
        1 => "GAME_SHUTDOWN",
        2 => "GAME_CLIENT_CONNECT",
        3 => "GAME_CLIENT_BEGIN",
        4 => "GAME_CLIENT_USERINFO_CHANGED",
        6 => "GAME_CLIENT_COMMAND",
        7 => "GAME_CLIENT_THINK",
        8 => "GAME_RUN_FRAME",
        else => "GAME_UNKNOWN",
    };
}

/// Call the native vmMain with the same arg shape the scenario driver uses,
/// emitting the trace headers so the oracle and native files align.
fn callNative(rec: *Recorder, callnum: c_int, a: [10]c_int) isize {
    rec.line("=== vmMain {s}({d}) ===", .{ callName(callnum), callnum });
    const r = native.vmMain(
        callnum,
        a[0],
        a[1],
        a[2],
        a[3],
        a[4],
        a[5],
        a[6],
        a[7],
        a[8],
        a[9],
        0,
        0,
    );
    rec.line("=== -> {d} ===", .{r});
    return r;
}

/// Pull the ordered trap-name sequence out of a trace file: every line of the
/// form `<seq> <NAME> ...` (skipping vmMain headers, prints, and footers).
fn trapSequence(alloc: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var list = std.ArrayList([]const u8).empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '=' or line[0] == '!' or line[0] == ' ') continue;
        // first field is the seq number, second is the trap name
        const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const rest = line[sp1 + 1 ..];
        const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        try list.append(alloc, rest[0..sp2]);
    }
    return list.toOwnedSlice(alloc);
}

/// One trap invocation plus the decoded annotation lines the recorder
/// wrote underneath it (`cs[640] = "unknown"`, `set: g_stamina = "0"`,
/// `link ent 65`, `srvcmd[-1]: print "..."`).  The raw integer args on
/// the trap line are a mix of QVM data-segment offsets and host pointers,
/// so they are meaningless to compare across the two implementations;
/// the annotations are the recorder's decoded view of the same call and
/// are directly comparable.  This is what turns the harness from a
/// call-order check into a value check.
const Call = struct {
    name: []const u8,
    ann: [][]const u8,
};

fn parseCalls(alloc: std.mem.Allocator, text: []const u8) ![]const Call {
    var calls = std.ArrayList(Call).empty;
    var ann = std.ArrayList([]const u8).empty;
    var cur: ?[]const u8 = null;

    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == ' ') {
            if (cur != null) {
                var s: usize = 0;
                while (s < line.len and line[s] == ' ') s += 1;
                try ann.append(alloc, line[s..]);
            }
            continue;
        }
        if (line[0] == '=' or line[0] == '!') continue;
        const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const rest = line[sp1 + 1 ..];
        const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        if (cur) |n| try calls.append(alloc, .{ .name = n, .ann = try ann.toOwnedSlice(alloc) });
        cur = rest[0..sp2];
        ann = std.ArrayList([]const u8).empty;
    }
    if (cur) |n| try calls.append(alloc, .{ .name = n, .ann = try ann.toOwnedSlice(alloc) });
    return calls.toOwnedSlice(alloc);
}

/// Compare two annotation lists, ignoring the per-call sequence numbers
/// the recorder embeds in some of them (they differ between runs).
/// Spacing of the representable float32 values at `x`'s magnitude.
fn f32Ulp(x: f32) f32 {
    const ax = @abs(x);
    if (ax == 0 or !std.math.isFinite(ax)) return std.math.floatEps(f32);
    const e = @floor(@log2(ax));
    return std.math.pow(f32, 2.0, e - 23.0);
}

const testing = std.testing;

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isNumChar(c: u8) bool {
    return c == '-' or c == '.' or isDigit(c);
}

/// Number-by-number comparison of two annotations, where a numeric field that
/// differs by at most two float32 ulp (at that field's own magnitude) counts as
/// equal and everything else must match byte for byte.
///
/// This exists because the annotation is printed with five decimals and the
/// coordinates are thousands of units out: one ulp at y = 1409 is 9.8e-5, so
/// "-893.29560,1409.36790" against "...36800" is a single bit of float32, not a
/// physics difference.  Without this the strict metric counted 254 such
/// last-bit pairs on ut4_abbey ffa and buried the handful of real ones; with it
/// the near misses are counted separately and nothing is hidden.
fn traceAnnClose(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const ca = a[i];
        const cb = b[j];
        const numeric = isNumChar;
        // A '-' only starts a number when a digit follows: the `->` between the
        // trace's start and end would otherwise be read as the number "-",
        // parseFloat would fail, and every pair on the line would count as a
        // real difference (which is exactly what the first version of this did).
        const is_num = isDigit(ca) or (ca == '-' and i + 1 < a.len and isDigit(a[i + 1]));
        const is_num_b = isDigit(cb) or (cb == '-' and j + 1 < b.len and isDigit(b[j + 1]));
        if (is_num and is_num_b) {
            var si = i;
            while (si < a.len and numeric(a[si])) si += 1;
            var sj = j;
            while (sj < b.len and numeric(b[sj])) sj += 1;
            const fa = std.fmt.parseFloat(f32, a[i..si]) catch return false;
            const fb = std.fmt.parseFloat(f32, b[j..sj]) catch return false;
            if (fa == fb) {
                i = si;
                j = sj;
                continue;
            }
            const tol = 2.0 * @max(f32Ulp(fa), f32Ulp(fb));
            if (@abs(fa - fb) > tol) return false;
            i = si;
            j = sj;
            continue;
        }
        if (ca != cb) return false;
        i += 1;
        j += 1;
    }
    return i == a.len and j == b.len;
}

/// True when the annotation pair is a trace line on both sides -- the only
/// annotations the ulp comparison is allowed to excuse.
fn bothTrace(a: []const u8, b: []const u8) bool {
    const ta = std.mem.trim(u8, a, " \t\r\n");
    const tb = std.mem.trim(u8, b, " \t\r\n");
    return std.mem.startsWith(u8, ta, "trace ") and std.mem.startsWith(u8, tb, "trace ");
}

/// `between(s,"mins=(",")")` -> the text between the two markers.
fn between(s: []const u8, open: []const u8, close: u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, s, open) orelse return null;
    const start = i + open.len;
    const j = std.mem.indexOfScalarPos(u8, s, start, close) orelse return null;
    return s[start..j];
}

/// The whitespace-terminated token following `label`.
fn tokAfter(s: []const u8, label: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, s, label) orelse return null;
    const start = i + label.len;
    var j = start;
    while (j < s.len and s[j] != ' ' and s[j] != '\n' and s[j] != '\r') j += 1;
    return s[start..j];
}

/// Count trace calls by their hull/contents signature.
///
/// This exists because the missing/extra histogram is keyed by trap NAME: an
/// equal number of G_TRACE calls with different shapes cancels to "0 missing,
/// 0 extra".  That blind spot hid a corpse limb that swept two thinks too long
/// on every map -- 2, 3, 4 and 5 extra ±15/clip=65537 sweeps -- until the
/// annotations were eyeballed.  The signature is (mins, maxs, mask, clip),
/// deliberately excluding positions: those are what the value comparison covers.
fn traceShapes(calls: []const Call, counts: *std.StringHashMap(usize), alloc: std.mem.Allocator) !void {
    for (calls) |c| {
        for (c.ann) |line| {
            const s = std.mem.trim(u8, line, " \t");
            if (!std.mem.startsWith(u8, s, "trace (")) continue;
            const mins = between(s, "mins=(", ')') orelse continue;
            const maxs = between(s, "maxs=(", ')') orelse continue;
            const mask = tokAfter(s, "mask=") orelse continue;
            const clip = tokAfter(s, "clip=") orelse continue;
            const key = try std.fmt.allocPrint(alloc, "{s} / {s} / mask={s} clip={s}", .{ mins, maxs, mask, clip });
            const g = try counts.getOrPut(key);
            if (!g.found_existing) g.value_ptr.* = 0;
            g.value_ptr.* += 1;
        }
    }
}

fn annDiff(a: []const []const u8, b: []const []const u8) ?[2][]const u8 {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        if (!std.mem.eql(u8, a[i], b[i])) return .{ a[i], b[i] };
    }
    if (a.len != b.len) {
        if (a.len > b.len) return .{ a[b.len], "<no corresponding call>" };
        return .{ "<no corresponding call>", b[a.len] };
    }
    return null;
}

/// Walk the two call streams in lockstep over the logic-trap sequence and
/// report value (annotation) divergence.  Stops at the first ordering
/// divergence, since past that point the streams no longer correspond.
fn valueDiff(
    ocalls: []const Call,
    ncalls: []const Call,
    max_show: usize,
) struct { checked: usize, bad: usize, near: usize, stopped: bool } {
    var oi: usize = 0;
    var ni: usize = 0;
    var checked: usize = 0;
    var bad: usize = 0;
    var near: usize = 0;
    var shown: usize = 0;
    var stopped = false;
    while (oi < ocalls.len and ni < ncalls.len) {
        const oc = ocalls[oi];
        const nc = ncalls[ni];
        if (isStructuralTrap(oc.name)) {
            oi += 1;
            continue;
        }
        if (isStructuralTrap(nc.name)) {
            ni += 1;
            continue;
        }
        if (!std.mem.eql(u8, oc.name, nc.name)) {
            stopped = true;
            break;
        }
        checked += 1;
        if (annDiff(oc.ann, nc.ann)) |d| {
            if (bothTrace(d[0], d[1]) and traceAnnClose(
                std.mem.trim(u8, d[0], " \t\r\n"),
                std.mem.trim(u8, d[1], " \t\r\n"),
            )) {
                near += 1;
            } else {
                bad += 1;
                if (shown < max_show) {
                    shown += 1;
                    std.debug.print("  #{d} {s}\n      oracle: {s}\n      native: {s}\n", .{ checked, oc.name, d[0], d[1] });
                }
            }
        }
        oi += 1;
        ni += 1;
    }
    return .{ .checked = checked, .bad = bad, .near = near, .stopped = stopped };
}

/// Pull the player's spawn body origin out of an oracle trace.
///
/// The first `trace (x,y,z)->...` annotation is the spawn-completion
/// ground probe, whose start point is the body origin.  That is the one
/// number in the whole trace that pins where the oracle decided to put the
/// player, which is what the harness needs to line the two sides up.
fn oracleSpawnOrigin(text: []const u8) ?[3]f32 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t");
        if (!std.mem.startsWith(u8, t, "trace (")) continue;
        const rest = t["trace (".len..];
        const close = std.mem.indexOfScalar(u8, rest, ')') orelse continue;
        var coords: [3]f32 = undefined;
        var cit = std.mem.splitScalar(u8, rest[0..close], ',');
        var i: usize = 0;
        while (i < 3) : (i += 1) {
            const tok = cit.next() orelse return null;
            coords[i] = std.fmt.parseFloat(f32, tok) catch return null;
        }
        return coords;
    }
    return null;
}

/// Point the native at the oracle's spawn instead of its own pick.
///
/// The port has no `G_PickPlayerStart` RNG, so the two sides chose
/// different spawn points and every downstream value -- trace origins,
/// velocities, collision results -- differed by a constant translation.
/// That made the value diff useless on any map with more than one spawn.
/// Pinning the index removes the RNG from the comparison, so what is left
/// is real signal about the physics and game logic.
/// Mirror the engine's SV_LinkEntity bookkeeping on our entity array: the
/// real server sets `r.linked`/bumps `r.linkcount` inside the engine, so
/// the shim reports links here and native diagnostics (BODY_DEBUG) read
/// truthful state.
fn shimLinkNotify(num: i32, linked: bool) callconv(.c) void {
    if (num < 0 or num >= native.MAX_GENTITIES) return;
    const ent = &native.g_entities[@intCast(num)];
    if (linked) {
        ent.r.linked = 1;
        ent.r.linkcount += 1;
    } else {
        ent.r.linked = 0;
    }
}

fn pinSpawn(oracle_text: []const u8) void {
    const o = oracleSpawnOrigin(oracle_text) orelse return;
    const idx = native.findSpawnIndex(o);
    if (idx >= 0) native.force_spawn_index = idx;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();

    const args = try init.minimal.args.toSlice(gpa);
    const oracle_path = if (args.len > 1) args[1] else "oracle.jsonl";
    const native_path = if (args.len > 2) args[2] else "native.jsonl";
    const map_name: []const u8 = if (args.len > 3) args[3] else "ut4_firingrange";
    const scenario: []const u8 = if (args.len > 4) args[4] else "boot";

    // ---- run the native module through the shim, record to native.jsonl ----
    // A native-mode Vm: entryPoint non-null makes vmargs.block pass the real
    // pointers the dll hands us straight through (no data-segment masking).
    var vm: Vm = std.mem.zeroes(Vm);
    vm.entryPoint = @ptrCast(&vm); // any non-null marker; native passthrough
    vm.dataBase = @ptrCast(&vm);
    vm.dataMask = @intCast(@sizeOf(Vm) - 1);

    const out = try std.Io.Dir.cwd().createFile(io, native_path, .{});
    defer out.close(io);
    var wbuf: [8192]u8 = undefined;
    var file_writer = out.writer(io, &wbuf);
    var rec = Recorder{ .buf = &.{}, .writer = &file_writer };

    var eng = Engine{};
    eng.vm = &vm;
    eng.rec = &rec;
    eng.io = io;
    eng.fs_root = "extracted/pk3";
    // Load the map's entity spawn text so the native spawnEntities loop
    // streams the same tokens the QVM oracle saw.
    const bsp_path = try std.fmt.allocPrint(gpa, "{s}/maps/{s}.bsp", .{ eng.fs_root, map_name });
    eng.entity_tokens = qvm_engine.loadEntityTokens(io, gpa, bsp_path) catch &.{};
    qvm_engine.link_notify = &shimLinkNotify;
    qvm_engine.attach(&eng);

    // Hand the native module the shim's variadic dispatcher.
    native.dllEntry(&qvm_engine.dllSyscall);

    if (init.environ_map.get("PROBE_NORM") != null) {
        native.probeNormals(std.mem.span(std.c.getenv("URTMAP") orelse "maps/ut4_mandolin.bsp"));
        return;
    }
    // Read the oracle before the scenarios run: the live paths need its
    // spawn origin to pin the native's spawn to the same point.
    const oracle_text = std.Io.Dir.cwd().readFileAlloc(io, oracle_path, gpa, .limited(1 << 26)) catch |e| {
        std.debug.print("qvmdiff: cannot read oracle {s}: {s}\n", .{ oracle_path, @errorName(e) });
        return;
    };

    std.debug.print("qvmdiff: running native '{s}' scenario...\n", .{scenario});
    if (init.environ_map.get("PMV_DEBUG") != null) native.setPmoveDebug(true);
    if (init.environ_map.get("PM_SLIDE_FRICT")) |v| native.slide_friction_override = std.fmt.parseFloat(f32, v) catch 0;
    if (init.environ_map.get("PM_SLIDE_ACCEL")) |v| native.slide_accel_override = std.fmt.parseFloat(f32, v) catch 0;
    if (init.environ_map.get("PM_SWAP_CLIP_ACCEL") != null) native.setSwapClipAccelerate(true);
    if (init.environ_map.get("PM_QUANTV") != null) native.setQuantizeV(true);
    if (init.environ_map.get("YAW_DEBUG") != null) native.yaw_debug = true;
    if (init.environ_map.get("MRS_DEBUG") != null) native.mrs_debug = true;
    if (init.environ_map.get("BODY_DEBUG") != null) native.setBodyDebug(true);
    if (init.environ_map.get("RNG_DEBUG") != null) native.setRngDebug(true);
    if (init.environ_map.get("WATER_DEBUG") != null) native.setWaterDebug(true);
    if (init.environ_map.get("STEP_DEBUG") != null) native.setStepDebug(true);
    if (std.mem.eql(u8, scenario, "live")) {
        // Mirror qvmrec's 'live': seed a team, connect, begin, join red
        // via the team command, then 20 frames holding the attack button.
        const ui = "\\name\\Tester\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        _ = callNative(&rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        pinSpawn(oracle_text);
        eng.setArgv(&.{ "team", "red" });
        _ = callNative(&rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        while (f < 20) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.buttons = 1; // BUTTON_ATTACK
            eng.setUsercmd(0, cmd);
            _ = callNative(&rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            _ = callNative(&rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = callNative(&rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "shot")) {
        // Mirror qvmrec's 'shot': init, connect, begin, then 20 frames of
        // the client holding the attack button, then shutdown.
        _ = callNative(&rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        while (f < 20) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.buttons = 1; // BUTTON_ATTACK
            eng.setUsercmd(0, cmd);
            _ = callNative(&rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            _ = callNative(&rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = callNative(&rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "wpn") or std.mem.eql(u8, scenario, "fire")) {
        // "fire" is wpn with the firing knobs already on — cheats, g_gametype 0, `give
        // all`, attack tapped per frame, 120 frames.  Those are exactly the things the
        // oracle needs before it emits a bullet trace, and each one on its own looks like
        // "the game refuses to shoot", so the combination is recorded as a scenario rather
        // than left in someone's shell history.  See docs/weapon-give.md.
        const firing = std.mem.eql(u8, scenario, "fire");
        // Mirror qvmrec's 'wpn': connect, join red, hand out a weapon at frame
        // 3 (QVMREC_WPN, default "mg"), then hold attack to the end.  Keep this
        // in lockstep with the recorder — the frame count and the give frame
        // must match, or the diff measures the script rather than the game.
        const wpn = init.environ_map.get("QVMREC_WPN") orelse if (firing) "all" else "mg";
        const ui = "\\name\\Gunner\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        if (init.environ_map.get("QVMREC_NOFREEZE") != null) native.skip_spawn_freeze = true;
        if (init.environ_map.get("QVMREC_FREEZEDEBUG") != null) native.freeze_debug = true;
        if (init.environ_map.get("QVMREC_STEPDEBUG") != null) native.setStepDebug(true);
        // (The ragdoll/gib debug flag is BODY_DEBUG, wired on the native-module path at
        // native-setup below.  A QVMREC_BODYDEBUG added here does nothing: this branch is
        // the QVM path, which the native diff never takes - which is exactly how a silent
        // instrument reads as "this code is dead".)
        // Mirror the recorder: `+set sv_cheats 1` is a pre-seed, in place before
        // the module registers the cvar, so the give below can be accepted.
        // Mirror of the recorder's QVMREC_GAMETYPE pre-seed (see tools/qvmrec/main.zig:
        // the fire path only runs in a gametype that does not wait on an objective round).
        if (init.environ_map.get("QVMREC_GAMETYPE")) |gt| eng.preSeed("g_gametype", gt)
        else if (firing) eng.preSeed("g_gametype", "0");
        if (firing or init.environ_map.get("QVMREC_CHEATS") != null) eng.preSeed("sv_cheats", "1");
        // QVMREC_NOWARMUP=1 asks for the round to start immediately: with warmup
        // running the game never leaves it in a 27-frame window, so the fire path
        // stays unreachable no matter which weapon is given.
        if (init.environ_map.get("QVMREC_NOWARMUP") != null) {
            eng.preSeed("g_doWarmup", "0");
            eng.preSeed("g_warmup", "0");
        }
        _ = callNative(&rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        // The port has no G_PickPlayerStart yet (see pinSpawn's comment), so pin
        // the spawn the oracle chose — otherwise the whole run is a constant
        // translation apart and the value diff says nothing about game logic.
        pinSpawn(oracle_text);
        eng.setArgv(&.{ "team", "red" });
        _ = callNative(&rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        // QVMREC_WPNFRAMES extends the run: with g_warmup the round only goes live
        // near frame 24, and a weapon raise alone eats what is left, so a 27-frame
        // run can never show a shot.  Use ~80 (4 s) to get live time to fire in.
        const wpn_frames: c_int = if (init.environ_map.get("QVMREC_WPNFRAMES")) |v|
            (std.fmt.parseInt(c_int, v, 10) catch 27)
        else if (firing)
            120
        else
            27;
        while (f < wpn_frames) : (f += 1) {
            eng.tick(50);
            // Mirror of the recorder's QVMREC_CMD probe (see tools/qvmrec/main.zig).
            if (f == 2) {
                if (init.environ_map.get("QVMREC_CMD")) |extra| {
                    var av = [_][]const u8{ extra, "" };
                    if (std.mem.indexOfScalar(u8, extra, ' ')) |sp| {
                        av[0] = extra[0..sp];
                        av[1] = extra[sp + 1 ..];
                    }
                    eng.setArgv(&av);
                    _ = callNative(&rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                }
            }
            if (f == 3) {
                eng.setArgv(&.{ "give", wpn });
                _ = callNative(&rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            }
            var cmd = qvm_engine.UserCmd{};
            if (f > 4 and init.environ_map.get("QVMREC_NOATTACK") == null) cmd.buttons = 1;
            // QVMREC_ATTACKPULSE=1 taps the button instead of holding it: a fire path
            // keyed on the transition rather than the level looks identical to a game
            // that refuses to shoot.
            // Tapped, not held: held, the oracle fires 3 times in 120 frames; tapped, 30.
            if (firing or init.environ_map.get("QVMREC_ATTACKPULSE") != null)
                cmd.buttons = if (@rem(f, 2) == 0) 1 else 0;
            // serverTime advances with the clock.  It was left at 0 in the first
            // version of this scenario, which is enough for pmove (movement matched
            // either way) but a weapon-fire path that measures time as
            // `cmd->serverTime - ps->weaponStateTime` can never elapse a frame.
            cmd.serverTime = @intCast(f * 50);
            eng.setUsercmd(0, cmd);
            _ = callNative(&rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            _ = callNative(&rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = callNative(&rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "move")) {
        // Mirror qvmrec's 'move': a live player that actually travels, so
        // the value diff compares real pmove traces, velocities and
        // collision results rather than a stationary player.
        const ui = "\\name\\Mover\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        _ = callNative(&rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        pinSpawn(oracle_text);
        eng.setArgv(&.{ "team", "red" });
        _ = callNative(&rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        while (f < 40) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.forwardmove = 127;
            cmd.rightmove = 40;
            cmd.angles = .{ 0, @intCast(f * 182), 0 }; // ~1 deg per frame
            if (@rem(f, 8) == 4) cmd.upmove = 127;
            eng.setUsercmd(0, cmd);
            _ = callNative(&rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            _ = callNative(&rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = callNative(&rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "ffa")) {
        // Mirror qvmrec's 'ffa': a free-for-all client that never issues a
        // `team` command and is spawned anyway, driven past the 1100 ms
        // PM_FREEZE so the diff compares live pmove and not a frozen stand.
        const ui = "\\name\\Free\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        eng.preSeed("g_gametype", "0");
        _ = callNative(&rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_USERINFO_CHANGED, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        // Pinned before BEGIN, unlike the team-game scenarios: free for all
        // spawns the body inside CLIENT_BEGIN, so the spawn point is chosen by
        // the time that call returns.
        pinSpawn(oracle_text);
        _ = callNative(&rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        while (f < 60) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.forwardmove = 127;
            cmd.rightmove = 40;
            cmd.angles = .{ 0, @intCast(f * 182), 0 }; // ~1 deg per frame
            if (@rem(f, 8) == 4) cmd.upmove = 127;
            eng.setUsercmd(0, cmd);
            _ = callNative(&rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            _ = callNative(&rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            // Mirror of qvmrec's `ffaprobe`, read straight off the port's own
            // playerState, so the two timelines can be read side by side.
            if (init.environ_map.get("NATIVE_PROBE") != null) {
                const st = native.probeState(0);
                std.debug.print("nprobe f={d} o=({d:.6},{d:.6},{d:.6}) v=({d:.6},{d:.6},{d:.6}) fl=0x{x} pt={d} ptype={d} ge={d}\n", .{
                    f,              st.origin[0],   st.origin[1],     st.origin[2],
                    st.velocity[0], st.velocity[1], st.velocity[2],   st.pm_flags,
                    st.pm_time,     st.pm_type,     st.ground_entity,
                });
            }
        }
        _ = callNative(&rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "ctf")) {
        // Mirror qvmrec's 'ctf': gametype 7 (Capture the Flag in this QVM's
        // numbering) pre-seeded before GAME_INIT so the native's
        // syncGametype() picks it up off the registered cvar instead of the
        // default 8, then drive the same movement profile as 'move'.
        const ui = "\\name\\Flagman\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        const gt = if (init.environ_map.get("QVMREC_GAMETYPE")) |v| v else "7";
        eng.preSeed("g_gametype", gt);
        _ = callNative(&rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        pinSpawn(oracle_text);
        eng.setArgv(&.{ "team", "red" });
        _ = callNative(&rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        while (f < 40) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.forwardmove = 127;
            cmd.rightmove = 40;
            cmd.angles = .{ 0, @intCast(f * 182), 0 }; // ~1 deg per frame
            if (@rem(f, 8) == 4) cmd.upmove = 127;
            eng.setUsercmd(0, cmd);
            _ = callNative(&rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            _ = callNative(&rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            if (init.environ_map.get("NATIVE_PROBE") != null) {
                const st = native.probeState(0);
                std.debug.print("nprobe f={d} o=({d:.6},{d:.6},{d:.6}) v=({d:.6},{d:.6},{d:.6}) pm={d} fl=0x{x} pt={d} ge={d} wl={d} w={d}\n", .{ f, st.origin[0], st.origin[1], st.origin[2], st.velocity[0], st.velocity[1], st.velocity[2], st.pm_type, st.pm_flags, st.pm_time, st.ground_entity, st.waterlevel, st.weapon });
            }
        }
        _ = callNative(&rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "dmg")) {
        // Mirror qvmrec's 'dmg': ctf boot (gt 7, warmup off), live red
        // spawn, idle until f35, then the `kill` console command — the
        // oracle for the suicide/death/corpse sequence.
        const ui = "\\name\\DamageMan\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        eng.preSeed("g_gametype", "7");
        _ = callNative(&rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        pinSpawn(oracle_text);
        eng.setArgv(&.{ "team", "red" });
        _ = callNative(&rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        const fmax: c_int = if (init.environ_map.get("NATIVE_LONG") != null) 700 else 60;
        while (f < fmax) : (f += 1) {
            eng.tick(50);
            eng.setUsercmd(0, qvm_engine.UserCmd{});
            _ = callNative(&rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            _ = callNative(&rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            if (init.environ_map.get("NATIVE_PROBE") != null) {
                const st = native.probeState(0);
                std.debug.print("nprobe f={d} o=({d:.4},{d:.4},{d:.4}) v=({d:.4},{d:.4},{d:.4}) fl=0x{x} pt={d}\n", .{ f, st.origin[0], st.origin[1], st.origin[2], st.velocity[0], st.velocity[1], st.velocity[2], st.pm_flags, st.pm_time });
            }
            if (f == 35) {
                eng.setArgv(&.{ "kill", "", "", "" });
                _ = callNative(&rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            }
        }
        _ = callNative(&rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else {
        _ = callNative(&rec, GAME_INIT, .{ 0, 12345, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        _ = callNative(&rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var frame: c_int = 0;
        while (frame < 10) : (frame += 1) {
            eng.tick(50);
            _ = callNative(&rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            _ = callNative(&rec, GAME_RUN_FRAME, .{ @intCast(frame * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = callNative(&rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    }
    file_writer.end() catch {};
    if (init.environ_map.get("QAGAME_DUMPENTS") != null) native.dumpEntClasses();
    std.debug.print("qvmdiff: wrote {d} lines to {s}\n", .{ rec.seq, native_path });

    // ---- read both traces and diff the trap-name sequences ----
    const native_text = std.Io.Dir.cwd().readFileAlloc(io, native_path, gpa, .limited(1 << 26)) catch |e| {
        std.debug.print("qvmdiff: cannot read native {s}: {s}\n", .{ native_path, @errorName(e) });
        return;
    };

    const oseq = try trapSequence(gpa, oracle_text);
    const nseq = try trapSequence(gpa, native_text);

    // Count occurrences per trap name in each sequence.
    var ocount = std.StringHashMap(usize).init(gpa);
    var ncount = std.StringHashMap(usize).init(gpa);
    for (oseq) |n| {
        const g = try ocount.getOrPut(n);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += 1;
    }
    for (nseq) |n| {
        const g = try ncount.getOrPut(n);
        if (!g.found_existing) g.value_ptr.* = 0;
        g.value_ptr.* += 1;
    }

    std.debug.print("\n=== differential: oracle {d} traps vs native {d} traps ===\n", .{ oseq.len, nseq.len });

    // Traps in oracle but missing/short in native.
    std.debug.print("\n-- missing in native (oracle fired, native didn't) --\n", .{});
    var missing: usize = 0;
    var struct_missing: usize = 0;
    var oit = ocount.iterator();
    while (oit.next()) |e| {
        const nc = ncount.get(e.key_ptr.*) orelse 0;
        if (nc < e.value_ptr.*) {
            if (isStructuralTrap(e.key_ptr.*)) {
                struct_missing += e.value_ptr.* - nc;
            } else {
                std.debug.print("  {s}: oracle {d}, native {d}\n", .{ e.key_ptr.*, e.value_ptr.*, nc });
                missing += e.value_ptr.* - nc;
            }
        }
    }
    if (missing == 0) std.debug.print("  (none)\n", .{});
    if (struct_missing > 0)
        std.debug.print("  [structural libc/math traps not counted as logic gap: {d}]\n", .{struct_missing});

    // Traps in native but not in oracle (extra).
    std.debug.print("\n-- extra in native (not in oracle) --\n", .{});
    var extra: usize = 0;
    var nit = ncount.iterator();
    while (nit.next()) |e| {
        const oc = ocount.get(e.key_ptr.*) orelse 0;
        if (oc == 0) {
            std.debug.print("  {s}: native {d}\n", .{ e.key_ptr.*, e.value_ptr.* });
            extra += e.value_ptr.*;
        }
    }
    if (extra == 0) std.debug.print("  (none)\n", .{});

    // First positional divergence — compared over the LOGIC trap sequence
    // only.  The QVM routes memcpy/memset/strncpy and the math helpers
    // through engine traps; a compiled native module does them inline, so
    // those structural traps can never line up positionally.  Filtering
    // them makes the ordering metric meaningful for a native port.
    std.debug.print("\n-- first positional divergence (logic traps only) --\n", .{});
    var ologic = std.ArrayList([]const u8).empty;
    var nlogic = std.ArrayList([]const u8).empty;
    for (oseq) |n| if (!isStructuralTrap(n)) try ologic.append(gpa, n);
    for (nseq) |n| if (!isStructuralTrap(n)) try nlogic.append(gpa, n);
    const minlen = @min(ologic.items.len, nlogic.items.len);
    var div: ?usize = null;
    for (0..minlen) |i| {
        if (!std.mem.eql(u8, ologic.items[i], nlogic.items[i])) {
            div = i;
            break;
        }
    }
    if (div) |d| {
        std.debug.print("  at logic trap #{d}: oracle={s} native={s}\n", .{ d, ologic.items[d], nlogic.items[d] });
        const ctx = 5;
        const start = if (d > ctx) d - ctx else 0;
        std.debug.print("  oracle[{d}..]: {s}\n", .{ start, joinSeq(gpa, ologic.items[start..@min(ologic.items.len, d + ctx + 1)]) });
        std.debug.print("  native[{d}..]: {s}\n", .{ start, joinSeq(gpa, nlogic.items[start..@min(nlogic.items.len, d + ctx + 1)]) });
    } else if (ologic.items.len == nlogic.items.len) {
        std.debug.print("  (logic sequences identical)\n", .{});
    } else {
        std.debug.print("  (common prefix matches; lengths differ)\n", .{});
    }

    // ---- value (argument) divergence ----
    // The name-sequence diff above proves the native calls the right traps
    // in the right order.  This section proves the calls carry the same
    // decoded values: configstring contents, cvar sets, server-command
    // text, link/unlink targets, entity tokens.
    std.debug.print("\n-- value divergence (decoded call arguments) --\n", .{});
    const ocalls = try parseCalls(gpa, oracle_text);
    const ncalls = try parseCalls(gpa, native_text);
    const vd = valueDiff(ocalls, ncalls, 400);
    // Shape-level comparison, which the name histogram above cannot do: an
    // equal number of G_TRACE calls with different hulls cancels to zero there.
    var oshapes = std.StringHashMap(usize).init(gpa);
    var nshapes = std.StringHashMap(usize).init(gpa);
    try traceShapes(ocalls, &oshapes, gpa);
    try traceShapes(ncalls, &nshapes, gpa);
    var shape_bad: usize = 0;
    std.debug.print("\n-- trace shape signatures (hull/contents; invisible to the name histogram) --\n", .{});
    var sit = oshapes.keyIterator();
    while (sit.next()) |k| {
        const oc2 = oshapes.get(k.*).?;
        const nc2 = nshapes.get(k.*) orelse 0;
        if (nc2 != oc2) {
            shape_bad += @abs(@as(isize, @intCast(nc2)) - @as(isize, @intCast(oc2)));
            std.debug.print("  {s}: oracle {d}, native {d}\n", .{ k.*, oc2, nc2 });
        }
    }
    var nit2 = nshapes.keyIterator();
    while (nit2.next()) |k| {
        if (oshapes.contains(k.*)) continue;
        const nc2 = nshapes.get(k.*).?;
        shape_bad += nc2;
        std.debug.print("  {s}: oracle 0, native {d}\n", .{ k.*, nc2 });
    }
    if (shape_bad == 0) std.debug.print("  (none)\n", .{});

    if (vd.checked == 0) {
        std.debug.print("  (no aligned logic traps to compare)\n", .{});
    } else if (vd.bad == 0 and !vd.stopped) {
        std.debug.print("  ({d} logic calls compared, all values identical)\n", .{vd.checked});
    } else {
        std.debug.print("  {d} of {d} compared calls differ in value{s}\n", .{
            vd.bad,
            vd.checked,
            if (vd.bad == 1) "" else "s",
        });
        if (vd.stopped) std.debug.print("  (comparison halted at the first ordering divergence)\n", .{});
    }

    std.debug.print("\nqvmdiff: {d} missing, {d} extra, {d} order, {d} value-diff\n", .{ missing, extra, if (div != null) @as(usize, 1) else 0, vd.bad });
    // Reported apart rather than folded into the count above: these are trace
    // fields that differ by at most two float32 ulp at their own magnitude, so
    // at coordinates of a few thousand units they are one or two bits, not
    // behaviour.  The value-diff number stays the strict one.
    if (vd.near > 0) std.debug.print("qvmdiff: {d} value-diffs within 2 f32 ulp (not counted)\n", .{vd.near});
    if (shape_bad > 0) std.debug.print("qvmdiff: {d} trace-shape signature deltas\n", .{shape_bad});
}

fn joinSeq(a: std.mem.Allocator, seq: []const []const u8) []const u8 {
    var buf = std.ArrayList(u8).empty;
    for (seq, 0..) |s, i| {
        if (i != 0) buf.append(a, ' ') catch {};
        buf.appendSlice(a, s) catch {};
    }
    return buf.toOwnedSlice(a) catch "";
}

/// Copy `base` with an equal-length substring swapped in (the fields are fixed
/// width in the annotation, so the line stays aligned).
fn annVariant(base: []const u8, needle: []const u8, with: []const u8) ![]u8 {
    const std_alloc = std.heap.page_allocator;
    const s = try std_alloc.alloc(u8, base.len);
    errdefer std_alloc.free(s);
    @memcpy(s, base);
    const n = std.mem.replace(u8, s, needle, with, s);
    try testing.expect(n >= 1); // the coordinate appears in both the arrow end and end=
    return s;
}

const base_trace_ann = "trace (-898.83930,1413.55110,-7.87500)->(-893.29560,1409.36790,-7.87500)" ++
    " mins=(-15.0,-15.0,-24.0) maxs=(15.0,15.0,45.0) mask=0 clip=33619969 | f=1.000000" ++
    " end=(-893.29560,1409.36790,-7.87500) norm=(0.00000,0.00000,1.00000) ent=1023 allsolid=0 start=0";

test "traceAnnClose excuses float32 ulp noise but not real divergence" {
    const alloc = std.heap.page_allocator;

    // One ulp at y = 1409 is 1.22e-4: that is a bit of float32, not behaviour.
    const one_ulp = try annVariant(base_trace_ann, "1409.36790", "1409.36800");
    defer alloc.free(one_ulp);
    try testing.expect(traceAnnClose(base_trace_ann, one_ulp));

    // 0.0088 is the size of the ut4_mandolin trajectory step this line of work
    // is about: that must still count as a difference.
    const real = try annVariant(base_trace_ann, "1409.36790", "1409.37670");
    defer alloc.free(real);
    try testing.expect(!traceAnnClose(base_trace_ann, real));

    // Entity numbers are not floats; one apart is a different entity.
    const other_ent = try annVariant(base_trace_ann, "ent=1023", "ent=1022");
    defer alloc.free(other_ent);
    try testing.expect(!traceAnnClose(base_trace_ann, other_ent));

    // The `->` between start and end is text.  Reading its '-' as the number
    // "-" made parseFloat fail and every trace on the line look different,
    // which is how the first version reported zero near misses on a run that
    // was almost entirely ulp noise.
    try testing.expect(traceAnnClose(base_trace_ann, base_trace_ann));
}
