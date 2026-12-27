//! tools/qvmrec — Phase 2 scenario driver + trace writer.
//!
//! Loads the real qagame QVM into the Zig interpreter, runs it under the
//! grey-box engine shim (src/game/qvm_engine.zig), and records every trap
//! call as a JSONL line: sequence number, trap name, the raw integer
//! arguments, and the trap's return value.  This trace is the oracle the
//! native port (qagame_native.zig) is diffed against in phase 3.
//!
//! Usage:
//!   zig build qvmrec -- [qvm_path] [out.jsonl] [scenario]
//!
//! Scenarios: boot | shot | round   (boot = init + connect + a few frames)
const std = @import("std");
const harness = @import("vm_harness");
const t = harness.types;
const interp = harness.interp;
comptime {
    _ = interp;
} // force interp.zig (and its exports) into the binary
const qvm_engine = @import("qvm_engine");
const trap_names = @import("trap_names");

const Vm = t.Vm;
const Engine = qvm_engine.Engine;
const Recorder = qvm_engine.Recorder;

/// Target for the in-stream RNG trace (see the QVMREC_RNGTRACE block in main).
var rng_rec: ?*Recorder = null;

fn rngWatchToStream(ms: i64, pc: u32, addr: u32, old: u32, new: u32) void {
    const r = rng_rec orelse return;
    r.line("00000 TRAP_RNGDRAW 0 0 0 0 0", .{});
    r.line("    rng ms={d} pc={x} addr={x} {x} -> {x} masked={d}", .{
        ms, pc, addr, old, new, new & 32767,
    });
}

/// Target for the in-stream store trace (see the QVMREC_ST block in main).
var store_rec: ?*Recorder = null;
/// Carried on every record so a window that spans several frames is still attributable.
var store_frame: i32 = 0;

fn storeToStream(pc: u32, addr: u32, value: i32) void {
    const r = store_rec orelse return;
    r.line("WS {d} {x} {x} {x}", .{ store_frame, pc, addr, value });
}

fn blkToStream(pc: u32, dst: u32, src: u32, len: u32, w0: u32, w1: u32, w2: u32) void {
    const r = store_rec orelse return;
    const f0: f32 = @bitCast(w0);
    const f1: f32 = @bitCast(w1);
    const f2: f32 = @bitCast(w2);
    r.line("BC {d} {x} dst={x} src={x} len={d} {x} {x} {x} as_f={d:.6},{d:.6},{d:.6}", .{
        store_frame, pc, dst, src, len, w0, w1, w2, f0, f1, f2,
    });
}

/// Frame boundaries go into the stream too: without them the store window can only be chosen from
/// a guessed frame↔ms mapping, and every wrong guess produced a large, confident, empty trace.
fn frameMark(fr: i32) void {
    const r = store_rec orelse return;
    r.line("FRAME {d}", .{fr});
}

// interp.zig exports these with the C ABI; extern them to call in-binary.
extern fn VM_PrepareInterpreter(vm: *Vm, header: *t.Header) void;
extern fn VM_CallInterpreted(vm: *Vm, args: [*]const c_int) c_int;
extern fn VM_LocateAndDump(vm: *Vm, want: i32, back: i32, fwd: i32) void;

extern fn qvmrec_catch(
    fn_ptr: *const fn (vm: ?*anyopaque, args: [*]const c_int) callconv(.c) c_int,
    vm: ?*anyopaque,
    args: [*]const c_int,
    result: *c_int,
    err: *?[*:0]const u8,
) c_int;

const STACK_SIZE = 0x20000;

// vmMain call numbers (gameExport_t, code/game/g_public.h:407)
const GAME_INIT: c_int = 0;
const GAME_SHUTDOWN: c_int = 1;
const GAME_CLIENT_CONNECT: c_int = 2;
const GAME_CLIENT_BEGIN: c_int = 3;
const GAME_CLIENT_USERINFO_CHANGED: c_int = 4;
const GAME_CLIENT_DISCONNECT: c_int = 5;
const GAME_CLIENT_COMMAND: c_int = 6;
const GAME_CLIENT_THINK: c_int = 7;
const GAME_RUN_FRAME: c_int = 8;
const GAME_CONSOLE_COMMAND: c_int = 9;

/// vmMain entry names (gameExport_t) for the trace header lines.
fn frameMsToInterp(ms: i64) void {
    interp.frame_ms = ms;
}

fn callName(callnum: c_int) []const u8 {
    return switch (callnum) {
        GAME_INIT => "GAME_INIT",
        GAME_SHUTDOWN => "GAME_SHUTDOWN",
        GAME_CLIENT_CONNECT => "GAME_CLIENT_CONNECT",
        GAME_CLIENT_BEGIN => "GAME_CLIENT_BEGIN",
        GAME_CLIENT_USERINFO_CHANGED => "GAME_CLIENT_USERINFO_CHANGED",
        GAME_CLIENT_DISCONNECT => "GAME_CLIENT_DISCONNECT",
        GAME_CLIENT_COMMAND => "GAME_CLIENT_COMMAND",
        GAME_CLIENT_THINK => "GAME_CLIENT_THINK",
        GAME_RUN_FRAME => "GAME_RUN_FRAME",
        GAME_CONSOLE_COMMAND => "GAME_CONSOLE_COMMAND",
        else => "UNKNOWN_CALL",
    };
}

/// A vmMain entry wrapped for qvmrec_catch (which needs a plain
/// (vm, args) -> int C function).
fn vmCall(vm_ptr: ?*anyopaque, args: [*]const c_int) callconv(.c) c_int {
    const vm: *Vm = @ptrCast(@alignCast(vm_ptr.?));
    return VM_CallInterpreted(vm, args);
}

/// Load a .qvm file into a freshly prepared interpreter VM.  Mirrors
/// vm.zig's loadQvm but reads from disk with the Io API and allocates
/// the data segment with the C Hunk_Alloc (calloc) so no engine is needed.
fn loadQvm(io: std.Io, path: []const u8, gpa: std.mem.Allocator) !*Vm {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 24));
    // The interpreter reads the header AND the code that follows it from
    // one contiguous buffer, so `data` must stay alive until after
    // VM_PrepareInterpreter.  Freed at the end of this function.
    errdefer gpa.free(data);

    // Parse the header (little-endian on disk).  readInt is alignment-safe
    // against the byte slice.
    const w = struct {
        fn word(d: []const u8, i: usize) i32 {
            return std.mem.readInt(i32, d[i * 4 ..][0..4], .little);
        }
    }.word;
    var h = t.Header{
        .vmMagic = w(data, 0),
        .instructionCount = w(data, 1),
        .codeOffset = w(data, 2),
        .codeLength = w(data, 3),
        .dataOffset = w(data, 4),
        .dataLength = w(data, 5),
        .litLength = w(data, 6),
        .bssLength = w(data, 7),
        .jtrgLength = if (w(data, 0) == t.VM_MAGIC_VER2) w(data, 8) else 0,
    };
    if (h.vmMagic != t.VM_MAGIC and h.vmMagic != t.VM_MAGIC_VER2) {
        return error.BadQvmMagic;
    }
    // Already native: the file is little-endian and we read it as such.
    _ = &h;

    const total = h.dataLength + h.litLength + h.bssLength;
    var shift: u6 = 0;
    while ((@as(i64, 1) << @intCast(shift)) < total) shift += 1;
    const data_len: usize = @intCast(@as(i64, 1) << @intCast(shift));

    // The Vm struct itself lives on the heap; the data segment from Hunk.
    const vm = try gpa.create(Vm);
    vm.* = std.mem.zeroes(Vm);
    @memcpy(vm.name[0..@min(path.len, vm.name.len - 1)], path[0..@min(path.len, vm.name.len - 1)]);
    vm.name[@min(path.len, vm.name.len - 1)] = 0;

    const base = t.Hunk_Alloc(@intCast(data_len + 4), t.h_high).?;
    vm.dataBase = @ptrCast(base);
    vm.dataMask = @intCast(data_len - 1);

    // Copy the initialised data + literal segments from the file.
    const init_len: usize = @intCast(h.dataLength + h.litLength);
    const dbase: [*]u8 = @ptrCast(base);
    @memcpy(dbase[0..init_len], data[@intCast(h.dataOffset)..][0..init_len]);
    swapWords(dbase, @intCast(h.dataLength));

    if (h.vmMagic == t.VM_MAGIC_VER2) {
        const jlen: usize = @intCast(h.jtrgLength);
        const jt = t.Hunk_Alloc(@intCast(jlen), t.h_high).?;
        vm.jumpTableTargets = @ptrCast(jt);
        vm.numJumpTableTargets = @intCast(jlen >> 2);
        const doff: usize = @intCast(h.dataOffset);
        const joff: usize = doff + init_len;
        @memcpy(@as([*]u8, @ptrCast(jt))[0..jlen], data[joff..][0..jlen]);
        swapWords(@as([*]u8, @ptrCast(jt)), jlen);
    }

    vm.instructionPointersLength = h.instructionCount * 4;
    const ips = t.Hunk_Alloc(@intCast(vm.instructionPointersLength), t.h_high).?;
    vm.instructionPointers = @ptrCast(@alignCast(ips));
    vm.codeLength = h.codeLength;
    vm.compiled = 0;

    // Pass the file buffer itself as the header: the interpreter indexes
    // code as (header + codeOffset), exactly as the C loader does.  The
    // buffer's header words are little-endian, which is native here.
    VM_PrepareInterpreter(vm, @ptrCast(@alignCast(data.ptr)));
    gpa.free(data);

    vm.programStack = vm.dataMask + 1;
    vm.stackBottom = vm.programStack - STACK_SIZE;
    return vm;
}

fn swapWords(p: [*]u8, len: usize) void {
    if (@import("builtin").cpu.arch.endian() == .little) return;
    var n: usize = 0;
    while (n + 4 <= len) : (n += 4) {
        const w: *align(1) i32 = @ptrCast(p + n);
        w.* = std.mem.littleToNative(i32, w.*);
    }
}

/// Call vmMain with the given call number and up to 10 integer args.
fn callVmMain(vm: *Vm, rec: *Recorder, callnum: c_int, a: [10]c_int) c_int {
    var args: [11]c_int = undefined;
    args[0] = callnum;
    @memcpy(args[1..], &a);
    var result: c_int = 0;
    var err: ?[*:0]const u8 = null;
    rec.line("=== vmMain {s}({d}) ===", .{ callName(callnum), callnum });
    const caught = qvmrec_catch(vmCall, vm, &args, &result, &err);
    if (caught != 0) {
        const msg = if (err) |e| std.mem.span(e) else "unknown";
        rec.line("!!! Com_Error: {s}", .{msg});
        // Reset the program stack so the VM is re-runnable, as the engine
        // does after a drop.
        vm.programStack = vm.dataMask + 1;
        return -1;
    }
    rec.line("=== -> {d} ===", .{result});
    return result;
}

var g_eng: ?*qvm_engine.Engine = null;

fn enterScan() void {
    if (g_eng) |e| e.scanAngles();
}

fn callTraceEnter() void {
    std.debug.print("CALLER pc={x}\n", .{interp.last_enter_caller_pc});
    // When the gib yaw draw (func36717 from pc 9522b) is about to run,
    // dump the RNG state so native can be checked against the pre-gib state.
    if (interp.last_enter_caller_pc == 0x9522b) {
        if (g_eng) |e| std.debug.print("PRE-GIB 0x5234={x}\n", .{@as(u32, @bitCast(e.readGlobalInt(0x5234)))});
    }
}

/// Dump client 0's `gclient_t` as decimal words so a state change that never
/// reaches a trap — the inventory an accepted `give` writes — becomes visible:
/// dump before and after, then diff the words.
fn dumpClient0(label: []const u8) void {
    const e = g_eng orelse return;
    const cbase: usize = @intCast(e.readGlobalInt(34091368 + 520));
    if (cbase <= 0) return;
    var off: usize = 0;
    while (off < 4400) : (off += 4) {
        std.debug.print("CL0 {s} {d} {d}\n", .{ label, off, e.readGlobalInt(cbase + off) });
    }
}

/// func148853 — the once-per-frame box scan ClientThink makes — iterates the
/// entities it finds and keeps only those whose `gentity_t+540` holds the magic
/// marker -487254211 (0xe2f5173d).  Rather than infer what that marks, read it:
/// print every entity carrying it, with the fields that identify it.
fn markScan() void {
    const e = g_eng orelse return;
    const MARK: i32 = -487254211;
    var n: usize = 0;
    var hits: usize = 0;
    while (n < 1100) : (n += 1) {
        const b = 34091368 + n * 880;
        if (e.readGlobalInt(b + 540) != MARK) continue;
        hits += 1;
        if (hits > 12) break;
        const o = [_]f32{ @bitCast(e.readGlobalInt(b + 24)), @bitCast(e.readGlobalInt(b + 28)), @bitCast(e.readGlobalInt(b + 32)) };
        std.debug.print("MARKED {d}: free={d} freeNum={d} origin=({d:.1},{d:.1},{d:.1}) eType={d} eFlags={d} modelindex={d} classname_ptr={d} client={d}\n", .{
            n,
            e.readGlobalInt(b + 824),
            e.readGlobalInt(b + 4),
            o[0],
            o[1],
            o[2],
            e.readGlobalInt(b + 8),
            e.readGlobalInt(b + 36),
            e.readGlobalInt(b + 12),
            e.readGlobalInt(b + 44),
            e.readGlobalInt(b + 520),
        });
    }
    std.debug.print("MARKED total={d}\n", .{hits});
}

fn partScan() void {
    // At function entry the args are on the VM stack; r0 pushed = the
    // gentity heap pointer.  Reading it needs stack access, so instead
    // dump all known corpse-part slots via the entityState base: parts
    // 407..410 share the gentity layout documented in the ragdoll notes
    // (origin +24, vel +36, bbox +436/+448, mask +588, flag +824).
    if (g_eng) |e| {
        // The corpse-part entity slots are map-dependent (mandolin 407..410,
        // other maps allocate them elsewhere).  Scan the whole gentity heap
        // and print only slots that carry a live flight velocity, so the
        // per-frame limb velocity transition is observable on every map.
        var n: usize = 1;
        while (n < 1100) : (n += 1) {
            const p: usize = 34091368 + n * 880;
            const o = [_]f32{ @bitCast(e.readGlobalInt(p + 24)), @bitCast(e.readGlobalInt(p + 28)), @bitCast(e.readGlobalInt(p + 32)) };
            const v = [_]f32{ @bitCast(e.readGlobalInt(p + 36)), @bitCast(e.readGlobalInt(p + 40)), @bitCast(e.readGlobalInt(p + 44)) };
            const sp2 = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
            if (sp2 > 1.0) {
                std.debug.print("PART {d}: o=({d:.4},{d:.4},{d:.4}) v=({d:.4},{d:.4},{d:.4}) f824={d} m588={d}\n", .{ n, o[0], o[1], o[2], v[0], v[1], v[2], e.readGlobalInt(p + 824), e.readGlobalInt(p + 588) });
            }
        }
    }
}

fn teamscanEnter() void {
    if (g_eng) |e| e.teamScanEntry();
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();

    const args = try init.minimal.args.toSlice(gpa);
    const qvm_path = if (args.len > 1) args[1] else "extracted/pk3/vm/qagame.qvm";
    const out_path = if (args.len > 2) args[2] else "trace.jsonl";
    const scenario: []const u8 = if (args.len > 3) args[3] else "boot";
    const map_name: ?[]const u8 = if (args.len > 4) args[4] else null;

    const out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer out.close(io);
    var wbuf: [8192]u8 = undefined;
    var file_writer = out.writer(io, &wbuf);

    var rec = Recorder{ .buf = &.{}, .writer = &file_writer };
    var eng = Engine{};

    std.debug.print("qvmrec: loading {s}...\n", .{qvm_path});
    const vm = try loadQvm(io, qvm_path, gpa);
    eng.vm = vm;
    eng.rec = &rec;
    eng.io = io;
    eng.fs_root = "extracted/pk3";
    qvm_engine.attach(&eng);
    g_eng = &eng;
    vm.systemCall = qvm_engine.engineSyscall;
    // QVMREC_PC=1 dumps `TRAP <num> pc=<hex>` to stderr for every trap,
    // so a trap seen in the oracle trace can be tied back to a line of
    // extracted/disasm/qagame.qvm.txt.
    if (init.environ_map.get("QVMREC_PC") != null) {
        harness.interp.trace_syscalls = true;
    }
    // Mirror the game clock into the interpreter so watchpoint and call-trace lines can
    // be attributed to a frame; goes through a sink because qvm_engine must not link
    // interp.zig (see qvm_engine.clock_sink).
    qvm_engine.clock_sink = &frameMsToInterp;
    // Hand the shim a way to name the issuing bytecode pc in its dumps.
    qvm_engine.read_pc_hook = &harness.interp.lastSyscallPc;
    // QVMREC_ARGPC=0x<hex> dumps the raw arg words and the vec3 each one
    // points at, for the system call issued from that pc.  Settles which
    // struct field a given ARG slot actually carries, instead of inferring
    // it from the disassembly listing.
    if (init.environ_map.get("QVMREC_ARGPC")) |v| {
        harness.interp.dump_args_pc = std.fmt.parseInt(u32, v, 0) catch 0xFFFF_FFFF;
    }
    // QVMREC_CALL=<instr> prints `CALL <instr> from pc=<hex>` whenever a
    // call targets the function starting at that instruction, naming the
    // disassembly line of the caller.
    if (init.environ_map.get("QVMREC_CALL")) |v| {
        harness.interp.trace_call_instr = std.fmt.parseInt(u32, v, 0) catch 0xFFFF_FFFF;
    }
    if (init.environ_map.get("QVMREC_DUMP") != null) eng.dump_pmove = true;
    if (init.environ_map.get("LINK_PC_DEBUG") != null) eng.link_pc = true;
    if (init.environ_map.get("QVMREC_ENTER")) |v| {
        harness.interp.enter_instr = std.fmt.parseInt(u32, v, 0) catch 0xFFFF_FFFF;
        harness.interp.enter_fn = &enterScan;
    }
    if (init.environ_map.get("QVMREC_PART")) |v| {
        // Dump the ragdoll part's mutable state (origin/vel/bbox/mask/flag)
        // every time the given function index is entered.
        harness.interp.enter_instr = std.fmt.parseInt(u32, v, 0) catch 0xFFFF_FFFF;
        harness.interp.enter_fn = &partScan;
    }
    if (init.environ_map.get("QVMREC_SCANTGT")) |tg| eng.scan_target = std.fmt.parseInt(i32, tg, 0) catch eng.scan_target;
    if (init.environ_map.get("QVMREC_SCANTRAP")) |tg| eng.scan_trace_pc = std.fmt.parseInt(u32, tg, 0) catch eng.scan_trace_pc;
    if (init.environ_map.get("QVMREC_CSPC")) |cp| eng.cs_pc_watch = std.fmt.parseInt(i32, cp, 0) catch -1;
    if (init.environ_map.get("QVMREC_WPC")) |cp| interp.watch_pc_dump = std.fmt.parseInt(i32, cp, 0) catch -1;
    if (init.environ_map.get("QVMREC_GIBPROBE") != null) interp.watch_gib_probe = true;
    if (init.environ_map.get("QVMREC_WP")) |wp| {
        var it = std.mem.splitScalar(u8, wp, ',');
        interp.watch_addr = std.fmt.parseInt(i32, it.first(), 0) catch 0;
        interp.watch_len = if (it.next()) |l| std.fmt.parseInt(i32, l, 0) catch 0 else 4;
    }
    if (init.environ_map.get("QVMREC_CVARGLOB")) |cg| eng.cvar_glob_watch = cg;
    if (init.environ_map.get("QVMREC_LINKES")) |le| {
        eng.link_es = 1;
        var it = std.mem.tokenizeScalar(u8, le, ',');
        if (it.next()) |lo| eng.link_es_lo = std.fmt.parseInt(i32, lo, 0) catch eng.link_es_lo;
        if (it.next()) |hi| eng.link_es_hi = std.fmt.parseInt(i32, hi, 0) catch eng.link_es_hi;
        if (it.next()) |n| eng.link_es_words = std.fmt.parseInt(usize, n, 0) catch eng.link_es_words;
    }
    if (init.environ_map.get("QVMREC_WATCH")) |v| {
        // QVMREC_WATCH=<addr>[,<len>]  (hex/dec, default len 4)
        var wit = std.mem.splitScalar(u8, v, ',');
        harness.interp.watch_addr = std.fmt.parseInt(i32, wit.first(), 0) catch 0;
        harness.interp.watch_len = if (wit.next()) |l| std.fmt.parseInt(i32, l, 0) catch 4 else 4;
        // QVMREC_RNGTRACE=1 also writes each watched store INTO the record stream as
        // `TRAP_RNGDRAW`, so the writes share ordering with the traps that issued them.  On
        // stderr they are only attributable to a rough point inside a frame — the mirrored
        // frame_ms steps 150,100,150,100,100,200 in an 800 ms cycle, so it records where in a
        // frame a store happened, not which frame — which is exactly what blocked pairing the
        // game's RNG draws with its per-shot bullet directions (docs/weapon-give.md).
        // qvmdiff treats TRAP_RNGDRAW as structural, so enabling this changes no scenario's
        // numbers: verified by diffing a fire oracle recorded with the flag against the normal
        // one, both giving 0 missing / 0 extra / 1 order / 18 value.
        if (init.environ_map.get("QVMREC_RNGTRACE") != null) {
            rng_rec = &rec;
            harness.interp.watch_sink = &rngWatchToStream;
        }
    }
    if (init.environ_map.get("QVMREC_WPC_HI")) |v| interp.watch_dump_hi = std.fmt.parseInt(i32, v, 0) catch 168;
    if (init.environ_map.get("QVMREC_DBGCALLS")) |v| {
        harness.interp.dbg_calls = std.fmt.parseInt(u32, v, 10) catch 20;
    }
    if (init.environ_map.get("QVMREC_TEAMSCAN") != null) {
        eng.team_scan = true;
        harness.interp.enter_instr = 2344;
        harness.interp.trace_call_instr = 2344;
        harness.interp.enter_fn = &teamscanEnter;
    }
    if (init.environ_map.get("QVMREC_VSQRT") != null) eng.dump_vsqrt = true;
    // Optional trace window for the struct dump; defaults to 1..25.
    if (init.environ_map.get("QVMREC_DUMP_FROM")) |v| {
        eng.dump_from = std.fmt.parseInt(usize, v, 10) catch eng.dump_from;
    }
    if (init.environ_map.get("QVMREC_DUMP_TO")) |v| {
        eng.dump_to = std.fmt.parseInt(usize, v, 10) catch eng.dump_to;
    }

    // Provide the map's entity strings so G_GET_ENTITY_TOKEN feeds the
    // game real spawn points / entities (otherwise it boots with none and
    // errors "Couldn't find a spawn point").
    if (map_name) |mn| {
        const bsp_path = try std.fmt.allocPrint(gpa, "{s}/maps/{s}.bsp", .{ eng.fs_root, mn });
        eng.entity_tokens = try parseEntityLump(io, gpa, bsp_path);
        std.debug.print("qvmrec: loaded {d} entities from {s}\n", .{ eng.entity_tokens.len, bsp_path });
    }

    // Install the real BSP so trap_Trace returns actual collision results.
    // This used to be clearWorld(), which made every trace come back
    // fraction 1.0 -- the oracle recorded what the QVM asked for but never
    // what it hit, so a native module tracing against the real map could
    // not agree with it on any clipped result.
    if (map_name) |mn| {
        var path: [512:0]u8 = undefined;
        const s = std.fmt.bufPrint(&path, "maps/{s}.bsp", .{mn}) catch "maps/none.bsp";
        path[s.len] = 0;
        if (qvm_engine.world.loadWorld(&path)) {
            std.debug.print("qvmrec: world collision loaded from {s}\n", .{s});
        } else {
            std.debug.print("qvmrec: world collision FAILED to load {s}\n", .{s});
        }
    } else {
        qvm_engine.world.clearWorld();
    }

    std.debug.print("qvmrec: running '{s}' scenario...\n", .{scenario});

    // Each step stops the scenario if a vmMain call raised a Com_Error
    // (the game's trap_Error longjmps out, as in the real engine).
    var ok = true;
    if (std.mem.eql(u8, scenario, "boot")) {
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 12345, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var frame: c_int = 0;
        while (ok and frame < 10) : (frame += 1) {
            eng.tick(50);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(frame * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "shot")) {
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        while (ok and f < 20) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.buttons = 1; // BUTTON_ATTACK
            eng.setUsercmd(0, cmd);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "wpn") or std.mem.eql(u8, scenario, "fire")) {
        // "fire" is wpn with the firing knobs already on — cheats, g_gametype 0, `give
        // all`, attack tapped per frame, 120 frames.  Those are exactly the things the
        // oracle needs before it emits a bullet trace, and each one on its own looks like
        // "the game refuses to shoot", so the combination is recorded as a scenario rather
        // than left in someone's shell history.  See docs/weapon-give.md.
        const firing = std.mem.eql(u8, scenario, "fire");
        // Weapon and inventory logic, which no other scenario reaches: spawn a
        // live player, hand it a weapon with "give <name>" (QVMREC_WPN, default
        // "mg"), then hold the attack button.  That exercises the item-by-name
        // give path, the ammo inventory and its configstrings, the per-weapon
        // fire timing and fire events, and for launcher-type weapons the whole
        // missile entity lifecycle.  A single frame counter spans all three
        // phases so the game clock the QVM sees keeps advancing.
        const wpn = init.environ_map.get("QVMREC_WPN") orelse if (firing) "all" else "mg";
        // QVMREC_CHEATS=1 stands in for `+set sv_cheats 1` on the command line.
        // It has to be a PRE-SEED, before GAME_INIT: a real engine already holds
        // the cvar when the module registers it, and Cvar_RegisterVariable adopts
        // the engine's value over the module default.  Setting it after init is one
        // G_CVAR_UPDATE pass stale and `give` is still refused.
        if (firing or init.environ_map.get("QVMREC_CHEATS") != null) eng.preSeed("sv_cheats", "1");
        // QVMREC_GAMETYPE pins g_gametype before the module loads (0 = free for all).
        // ut4 objective rounds may need both teams before they truly start, and this
        // scenario joins exactly one, so a fire path gated on round state could stay shut
        // no matter what the client asks for.  FFA has no rounds to wait for.
        if (init.environ_map.get("QVMREC_GAMETYPE")) |gt| eng.preSeed("g_gametype", gt) else if (firing) eng.preSeed("g_gametype", "0");
        const ui = "\\name\\Gunner\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        // QVMREC_NOWARMUP=1 asks for the round to start immediately: with warmup
        // running the game never leaves it in a 27-frame window, so the fire path
        // stays unreachable no matter which weapon is given.
        if (init.environ_map.get("QVMREC_NOWARMUP") != null) {
            eng.preSeed("g_doWarmup", "0");
            eng.preSeed("g_warmup", "0");
        }
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        eng.setArgv(&.{ "team", "red" });
        ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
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
        while (ok and f < wpn_frames) : (f += 1) {
            eng.tick(50);
            // QVMREC_CMD is issued before the give, so a state-changing command
            // (a class pick, say) can be probed for whether it unblocks firing.
            if (f == 2) {
                if (init.environ_map.get("QVMREC_CMD")) |extra| {
                    var av = [_][]const u8{ extra, "" };
                    if (std.mem.indexOfScalar(u8, extra, ' ')) |sp| {
                        av[0] = extra[0..sp];
                        av[1] = extra[sp + 1 ..];
                    }
                    eng.setArgv(&av);
                    ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                }
            }
            // Spawn completion lands the think after the join, so the weapon is
            // handed out once the player exists.
            if (f == 3) {
                // `give <wpn>` — accepted once sv_cheats is preseeded above (see the
                // QVMREC_CHEATS note).  With cheats off the game refuses here.
                // QVMREC_NOGIVE skips the give itself, to test whether handling a
                // client command during the freeze is what ends it.  (The earlier
                // version of this test used the live branch, where nothing ever
                // moves, so it could not see an unfreeze at all.)
                if (init.environ_map.get("QVMREC_NOGIVE") == null) {
                    eng.setArgv(&.{ "give", wpn });
                    ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                }
            }
            if (init.environ_map.get("QVMREC_MARKSCAN") != null and f == 12) markScan();
            if (init.environ_map.get("QVMREC_CLI0") != null and (f == 2 or f == 12)) {
                dumpClient0(if (f == 2) "pre" else "post");
            }
            // Dense sampling of the fields the two-frame diff flagged: one word that
            // went 0 -> 1 and two that grew by exactly 50 per frame.  If the freeze is
            // a flag plus a time threshold rather than a per-frame countdown, this is
            // where it shows.
            if (init.environ_map.get("QVMREC_FREEZEWATCH") != null) {
                if (g_eng) |e| {
                    const cb: usize = @intCast(e.readGlobalInt(34091368 + 520));
                    if (cb > 0) {
                        if (f == 0) std.debug.print("CLBASE cb={d} (watch cb+112 for equips)\n", .{cb});
                        // A probe here used to print fields at +20/+64/+220 off the pointer in
                        // global 0x2166ca0, hoping to identify func50746's guard.  It was
                        // removed on purpose: that pointer reads back VM-stack addresses and the
                        // fields were identical in g_gametype 0 and 3, so keeping a line that
                        // looks like a level field would be misleading.  See docs/weapon-give.md.
                        std.debug.print("FW f={d} t={d} c488={d} c4044={d} wpn0={d} wpn1={d} c4140={d} c4328={d} c4152={d}\n", .{
                            f,
                            f * 50,
                            e.readGlobalInt(cb + 488),
                            e.readGlobalInt(cb + 4044),
                            e.readGlobalInt(cb + 112),
                            e.readGlobalInt(cb + 116),
                            e.readGlobalInt(cb + 4140),
                            e.readGlobalInt(cb + 4328),
                            e.readGlobalInt(cb + 4152),
                        });
                    }
                }
            }
            // QVMREC_ST=<frame> turns the interpreter's store trace on for exactly one frame.
            // The pre-existing QVMREC_WDIFF/QVMREC_WA/QVMREC_WB trio does the same thing but sits
            // inside the `dmg` scenario branch, so setting QVMREC_WB alone silently produced
            // nothing on a firing run - a knob that prints nothing reads as "no stores happened".
            // QVMREC_ST accepts "42" or an inclusive range "5-12". A range is what actually works:
            // the store trace and the trap log share stdout, so with the shot's own frame inside the
            // window the G_TRACE line sits between the stores that filled its argument buffer.
            // Single-frame windows kept missing the shot (my frame↔ms mapping has been wrong here
            // repeatedly, and a window that misses prints an apparently-clean 70k-record trace).
            if (init.environ_map.get("QVMREC_ST")) |stf| {
                var lo: i32 = -1;
                var hi: i32 = -1;
                if (std.mem.indexOfScalar(u8, stf, '-')) |dash| {
                    lo = std.fmt.parseInt(i32, stf[0..dash], 10) catch -1;
                    hi = std.fmt.parseInt(i32, stf[dash + 1 ..], 10) catch lo;
                } else if (std.mem.eql(u8, stf, "all")) {
                    lo = std.math.minInt(i32);
                    hi = std.math.maxInt(i32);
                } else {
                    lo = std.fmt.parseInt(i32, stf, 10) catch -1;
                    hi = lo;
                }
                harness.interp.store_trace_on = (f >= lo and f <= hi);
                // Route the trace into the same file as the traps, and stamp frame boundaries, so
                // "which stores precede this G_TRACE" is a lookup in one stream.
                store_rec = &rec;
                store_frame = f;
                harness.interp.store_sink = storeToStream;
                harness.interp.blk_sink = blkToStream;
                // QVMREC_PCRANGE=lo-hi restricts the *streamed* records to one function's byte
                // range, which is what makes a whole-run trace affordable.
                if (init.environ_map.get("QVMREC_PCRANGE")) |pr| {
                    if (std.mem.indexOfScalar(u8, pr, '-')) |d| {
                        harness.interp.store_pc_lo =
                            std.fmt.parseInt(u32, pr[0..d], 10) catch 0;
                        harness.interp.store_pc_hi =
                            std.fmt.parseInt(u32, pr[d + 1 ..], 10) catch 0;
                    }
                }
                frameMark(f);
            }
            var cmd = qvm_engine.UserCmd{};
            if (f > 4 and init.environ_map.get("QVMREC_NOATTACK") == null) cmd.buttons = 1; // BUTTON_ATTACK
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
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "live")) {
        // Seed the client's userinfo with a team so the game spawns a LIVE
        // player (not a spectator) and exercises the weapon / damage path.
        const ui = "\\name\\Tester\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        // Join red as a live player via the client command (the connect
        // userinfo team does not spawn; the game's "team" command does).
        eng.setArgv(&.{ "team", "red" });
        ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        while (ok and f < 20) : (f += 1) {
            eng.tick(50);
            // QVMREC_CMD probe (same idea as the wpn branch): issue one extra
            // client command mid-run to test whether command handling itself ends
            // the spawn freeze.
            if (init.environ_map.get("QVMREC_CMD")) |extra| {
                if (f == 3) {
                    var av = [_][]const u8{ extra, "" };
                    if (std.mem.indexOfScalar(u8, extra, ' ')) |sp| {
                        av[0] = extra[0..sp];
                        av[1] = extra[sp + 1 ..];
                    }
                    eng.setArgv(&av);
                    ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                }
            }
            var cmd = qvm_engine.UserCmd{};
            cmd.buttons = 1; // BUTTON_ATTACK
            eng.setUsercmd(0, cmd);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "move")) {
        // A live player that actually travels.  Full forward move, a
        // steady sideways drift and a periodic jump, so pmove exercises
        // accelerate, friction, ground/air move and real collision
        // traces against the map instead of standing still.
        const ui = "\\name\\Mover\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        eng.setArgv(&.{ "team", "red" });
        ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        const nframes: c_int = if (init.environ_map.get("QVMREC_FRAMES")) |v| @intCast(std.fmt.parseInt(i64, v, 10) catch 40) else 40;
        while (ok and f < nframes) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.forwardmove = 127;
            cmd.rightmove = 40;
            cmd.angles = .{ 0, @intCast(f * 182), 0 }; // ~1 deg per frame
            if (@rem(f, 8) == 4) cmd.upmove = 127;
            eng.setUsercmd(0, cmd);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            if (init.environ_map.get("QVMREC_PROBE") != null) {
                const pcb: usize = if (eng.readGlobalInt(34091368 + 520) > 0) @intCast(eng.readGlobalInt(34091368 + 520)) else 0;
                std.debug.print("probe f={d} lt={d} acc215f194={d} sec2081a54={d} g2161088={d} g2161084={d} evseq={d} ev0={d} ev1={d} last464={d} fl=0x{x} ge={d}\n", .{ f, f * 50, eng.readGlobalInt(0x215f194), eng.readGlobalInt(0x2081a54), eng.readGlobalInt(0x2161088), eng.readGlobalInt(0x2161084), eng.readGlobalInt(pcb + 108), eng.readGlobalInt(pcb + 112), eng.readGlobalInt(pcb + 116), eng.readGlobalInt(pcb + 464), eng.readGlobalInt(pcb + 12), eng.readGlobalInt(pcb + 68) });
            }
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "stamina")) {
        // Same drive profile as `move`, but with g_stamina forced on.
        // g_stamina is "0" in every oracle recorded so far, which makes
        // the whole stamina/sweat mechanic unobservable -- no amount of
        // reading the QVM shows what it does.  This scenario exists to
        // turn the light on: if the trace does not change, the cvar is
        // not the gate we think it is.
        const ui = "\\name\\Runner\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        // g_stamina is refused outside Jump mode — the QVM prints
        // "^3WARNING: g_stamina can be changed only in Jump mode" and
        // resets it to 0.  The gate (func2950 @0x297d..0x29b2) allows the
        // change when a gametype global equals 9 or 10, so pre-seed one
        // before GAME_INIT registers it.  QVMREC_GAMETYPE overrides for
        // probing which value is actually Jump.
        const gt = if (init.environ_map.get("QVMREC_GAMETYPE")) |v| v else "9";
        eng.preSeed("g_gametype", gt);
        std.debug.print("qvmrec: pre-seeded g_gametype={s}\n", .{gt});
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        if (!eng.setCvar("g_stamina", "1")) {
            std.debug.print("qvmrec: g_stamina not registered -- cannot run stamina scenario\n", .{});
            return error.CvarMissing;
        }
        std.debug.print("qvmrec: forced g_stamina=1\n", .{});
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        eng.setArgv(&.{ "team", "red" });
        ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        while (ok and f < 60) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.forwardmove = 127; // sustained sprint, no strafe
            cmd.angles = .{ 0, @intCast(f * 182), 0 };
            eng.setUsercmd(0, cmd);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "ffa")) {
        // Free For All, exactly as a real client arrives: no `team` command
        // ever comes, and the game still spawns a live body.  The real
        // engine's games.log for the reference QVM says so in order --
        // ClientConnect, ClientUserinfoChanged (userinfo `t\0`, i.e. free),
        // ClientSpawn, ClientBegin -- so the spawn is driven by the userinfo
        // change and CLIENT_BEGIN, not by a join command.  `boot` cannot see
        // any of it: it stops at frame 10, inside the 1100 ms PM_FREEZE, and a
        // frozen player emits no collision traps at all.  This runs past the
        // freeze (QVMREC_FRAMES, default 60) with the same drive profile as
        // `move`, so pmove, ground traces and the spawn selection are all
        // exercised for a player that never joined a team.
        const ui = "\\name\\Free\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        const gt = if (init.environ_map.get("QVMREC_GAMETYPE")) |v| v else "0";
        eng.preSeed("g_gametype", gt);
        std.debug.print("qvmrec: pre-seeded g_gametype={s} (Free For All)\n", .{gt});
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        // SV_DirectConnect runs SV_UserinfoChanged before the client enters
        // the game; this is the call that makes URT spawn it.
        ok = ok and call(vm, &rec, GAME_CLIENT_USERINFO_CHANGED, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        const nframes: c_int = if (init.environ_map.get("QVMREC_FRAMES")) |v| @intCast(std.fmt.parseInt(i64, v, 10) catch 60) else 60;
        while (ok and f < nframes) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.forwardmove = 127;
            cmd.rightmove = 40;
            cmd.angles = .{ 0, @intCast(f * 182), 0 }; // ~1 deg per frame
            if (@rem(f, 8) == 4) cmd.upmove = 127;
            eng.setUsercmd(0, cmd);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            if (init.environ_map.get("QVMREC_PROBE") != null) {
                // Client 0's playerState each frame: origin, velocity, and the
                // flag/timer state the ground move branches on.  The trace log
                // shows where the body ended up but not how fast it was going,
                // and the `ffa` landing frames disagree in exactly that
                // (docs/free-for-all-spawn.md, "Open").  ps offsets: pm_type@4,
                // pm_flags@12, pm_time@16, origin@20, velocity@32, groundent@68.
                const client = eng.readGlobalInt(34091368 + 520);
                const cbase: usize = if (client > 0) @intCast(client) else 0;
                std.debug.print("ffaprobe f={d} o=({d:.6},{d:.6},{d:.6}) v=({d:.6},{d:.6},{d:.6}) fl=0x{x} pt={d} ptype={d} ge={d}\n", .{
                    f,
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 20))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 24))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 28))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 32))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 36))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 40))),
                    eng.readGlobalInt(cbase + 12),
                    eng.readGlobalInt(cbase + 16),
                    eng.readGlobalInt(cbase + 4),
                    eng.readGlobalInt(cbase + 68),
                });
            }
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "ctf")) {
        // Capture the Flag.  In this QVM's numbering CTF is gametype 7, read
        // off the name table at data offset 29452 (slot 7 of the table that
        // runs 29424='Free For All' .. 29468='Gun Game').  Cross-checked:
        // slot 9 is 'Jump Training', which is exactly the mode the stamina
        // gate admits, and slot 0 is 'Free For All', which is gametype 0 in
        // every URT release.  Pre-seed it so G_CVAR_REGISTER keeps 7 over
        // the module's default of 8, then play a live round.
        const ui = "\\name\\Flagman\\ready\\1\\clantag\\1\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        const gt = if (init.environ_map.get("QVMREC_GAMETYPE")) |v| v else "7";
        eng.preSeed("g_gametype", gt);
        if (init.environ_map.get("QVMREC_WSEC")) |wv| eng.preSeed("g_warmup", wv);
        std.debug.print("qvmrec: pre-seeded g_gametype={s} (CTF)\n", .{gt});
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        eng.setArgv(&.{ "team", "red" });
        ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        if (init.environ_map.get("QVMREC_FORCE_STATE")) |fs| {
            const v = std.fmt.parseInt(i32, fs, 0) catch 9;
            eng.writeGlobalInt(0x2082f24, v);
            std.debug.print("forced state={d} now={d}\n", .{ v, eng.readGlobalInt(0x2082f24) });
        }
        if (init.environ_map.get("QVMREC_GSDUMP") != null) {
            // gameState head: ps lives at 0x18CA0; q3 gameState_t header is
            // 0x18C bytes: [infoTargets,spawnParm,levelTime,round,roundTime,
            // numClients,numSpecators,numAliveClients,...] at base 0x18B14.
            var gi: usize = 0;
            var row: [1024]u8 = undefined;
            var n: usize = 0;
            // scan header candidates: 0x200 words before ps (0x18CA0)
            while (gi < 128) : (gi += 1) {
                const v = eng.readGlobalInt(0x18CA0 - 512 + gi * 4);
                if (v != 0) n += (try std.fmt.bufPrint(row[n..], "{x}:{d} ", .{ 0x18CA0 - 512 + gi * 4, v })).len;
            }
            std.debug.print("gsdump {s}\n", .{row[0..n]});
        }
        if (init.environ_map.get("QVMREC_2P") != null) {
            const ui2 = "\\name\\BlueBot\\team\\blue\\model\\gungnir\\ready\\1";
            @memcpy(eng.userinfo[1][0..ui2.len], ui2);
            eng.ui_len[1] = ui2.len;
            ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 1, 2, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            eng.setArgv(&.{ "team", "blue" });
            ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        var f: c_int = 0;
        // Warmup-scoped budget (the round/warmup state machine beyond this
        // is not yet ported natively); the native ctf scenario runs the same
        // count, so a bare oracle regen matches it.  Override with
        // QVMREC_FRAMES to capture longer rounds for state-machine study.
        const ctf_frames: c_int = if (init.environ_map.get("QVMREC_FRAMES")) |v| @intCast(std.fmt.parseInt(i64, v, 10) catch 40) else 40;
        while (ok and f < ctf_frames) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.forwardmove = 127;
            cmd.rightmove = 40;
            cmd.angles = .{ 0, @intCast(f * 182), 0 };
            if (@rem(f, 8) == 4) cmd.upmove = 127;
            eng.setUsercmd(0, cmd);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            if (init.environ_map.get("QVMREC_GSDUMP") != null and f == 20) {
                var ai: usize = 0;
                while (ai < 16) : (ai += 1) {
                    const a: usize = 0x2081590 + ai * 4;
                    std.debug.print("w2081 {x}={d}\n", .{ a, eng.readGlobalInt(a) });
                }
            }
            if (init.environ_map.get("QVMREC_GSDUMP") != null and f == 41) {
                var sl: usize = 1;
                while (sl <= 4) : (sl += 1) {
                    const clp = eng.readGlobalInt(34091368 + 880 * sl + 520);
                    const inuse = eng.readGlobalInt(34091368 + 880 * sl + 4);
                    const ox = if (clp > 0) eng.readGlobalInt(@as(usize, @intCast(clp)) + 20) else 0;
                    const pmv = if (clp > 0) eng.readGlobalInt(@as(usize, @intCast(clp)) + 4) else 0;
                    std.debug.print("slot{d} inuse={d} client={x} ox={d} pm={d}\n", .{ sl, inuse, clp, ox, pmv });
                }
            }
            if (init.environ_map.get("QVMREC_GSDUMP") != null and @rem(f, 20) == 0) {
                std.debug.print("wtrk f={d} 19cd8={d} gs={d} d68={d} d74={d} d88={d} da0={d} e70={d} cs40={d} cs44={d}\n", .{ f, eng.readGlobalInt(0x19cd8), eng.readGlobalInt(0x215f194), eng.readGlobalInt(0x19d68), eng.readGlobalInt(0x19d74), eng.readGlobalInt(0x19d88), eng.readGlobalInt(0x19da0), eng.readGlobalInt(0x19e70), eng.readGlobalInt(0x19c40), eng.readGlobalInt(0x19c44) });
            }
            if (init.environ_map.get("QVMREC_GSDUMP") != null and @rem(f, 5) == 0) {
                std.debug.print("trk f={d} 1c0={x} 1bc={x} 1c4={d} 1c8={d} 1cc={d} 1a4={d}\n", .{ f, eng.readGlobalInt(0x20831c0), eng.readGlobalInt(0x20831bc), eng.readGlobalInt(0x215f1c4), eng.readGlobalInt(0x215f1c8), eng.readGlobalInt(0x215f1cc), eng.readGlobalInt(0x215f1a4) });
            }
            if (init.environ_map.get("QVMREC_GSDUMP") != null and f == 20) {
                if (eng.readGlobalInt(0x200000) == 0x7f) {}
                const regs = [_][2]i32{.{ 0x2082f20, 0x2082f30 }};
                for (regs) |rg| {
                    var gj: usize = 0;
                    const words: usize = @intCast(@divTrunc(rg[1] - rg[0], 4));
                    while (gj < words) : (gj += 1) {
                        const a: usize = @intCast(rg[0] + @as(i32, @intCast(gj * 4)));
                        const v = eng.readGlobalInt(a);
                        if (v != 0) std.debug.print("gsd{d} {x}={d}\n", .{ f, a, v });
                    }
                }
            }
            // QVMREC_PROBE: per-frame ps event bookkeeping of client 0
            // (gentity_t+520 -> gclient_t; ps at client+0: eventSequence
            // @108, events[2] @112.., lastConsumedSeq @464), plus the
            // func154089 gate fields, to correlate spawns with trigger
            // conditions.  docs/mandolin-ctf-step-body.md.
            if (init.environ_map.get("QVMREC_PROBE") != null) {
                const client = eng.readGlobalInt(34091368 + 520);
                const cbase: usize = if (client > 0) @intCast(client) else 0;
                std.debug.print("probe f={d} evseq={d} ev0={d} ev1={d} last464={d} cl4396={d} cl4324={d} cl220={d} ent684={d}\n", .{ f, eng.readGlobalInt(cbase + 108), eng.readGlobalInt(cbase + 112), eng.readGlobalInt(cbase + 116), eng.readGlobalInt(cbase + 464), eng.readGlobalInt(cbase + 4396), eng.readGlobalInt(cbase + 4324), eng.readGlobalInt(cbase + 220), eng.readGlobalInt(34091368 + 684) });
                const gf = struct {
                    fn asf(iv: i32) f32 {
                        const u: u32 = @bitCast(iv);
                        return @bitCast(u);
                    }
                }.asf;
                std.debug.print("nprobe f={d} o=({d:.6},{d:.6},{d:.6}) v=({d:.6},{d:.6},{d:.6}) pm={d} fl=0x{x} pt={d} ge={d} wl={d} w={d}\n", .{ f, gf(eng.readGlobalInt(cbase + 20)), gf(eng.readGlobalInt(cbase + 24)), gf(eng.readGlobalInt(cbase + 28)), gf(eng.readGlobalInt(cbase + 32)), gf(eng.readGlobalInt(cbase + 36)), gf(eng.readGlobalInt(cbase + 40)), eng.readGlobalInt(cbase + 4), eng.readGlobalInt(cbase + 12), eng.readGlobalInt(cbase + 16), eng.readGlobalInt(cbase + 68), eng.readGlobalInt(cbase + 236), eng.readGlobalInt(cbase + 160) });
            }
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "dmg")) {
        if (init.environ_map.get("QVMREC_CALLTRACE")) |x0| {
            harness.interp.enter_instr = std.fmt.parseInt(u32, x0, 0) catch 0;
            harness.interp.enter_fn = &callTraceEnter;
        }
        // Damage recon: spawn a live ctf player, then issue the `kill`
        // console command (suicide => G_Damage with MOD_SUICIDE).  The
        // trap stream records the whole damage/death/respawn subsystem:
        // prints, events, configstring deltas, corpse entities.  This is
        // the specification for the native G_Damage port.
        const ui = "\\name\\DamageMan\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        eng.preSeed("g_gametype", "7");
        if (init.environ_map.get("QVMREC_NOWARM") != null) eng.preSeed("g_warmup", "0");
        const seed: i32 = if (init.environ_map.get("QVMREC_SEED")) |v| std.fmt.parseInt(i32, v, 0) catch 999 else 999;
        const brk = init.environ_map.get("QVMREC_BRKPROBE") != null;
        if (brk) interp.break_probe = true;
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, seed, 0, 0, 0, 0, 0, 0, 0, 0 });
        if (init.environ_map.get("QVMREC_RNGCKPT") != null) std.debug.print("RNGCKPT postinit 0x5234={x}\n", .{@as(u32, @bitCast(eng.readGlobalInt(0x5234)))});
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        // keep probe on through frames
        eng.setArgv(&.{ "team", "red" });
        ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        if (init.environ_map.get("QVMREC_FORCE_STATE")) |fs| {
            const v = std.fmt.parseInt(i32, fs, 0) catch 9;
            eng.writeGlobalInt(0x2082f24, v);
            std.debug.print("forced state={d} now={d}\n", .{ v, eng.readGlobalInt(0x2082f24) });
        }
        if (init.environ_map.get("QVMREC_2P") != null) {
            const ui2 = "\\name\\BlueBot\\team\\blue\\model\\gungnir";
            @memcpy(eng.userinfo[1][0..ui2.len], ui2);
            eng.ui_len[1] = ui2.len;
            ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 1, 2, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        var f: c_int = 0;
        const fmax: c_int = if (init.environ_map.get("QVMREC_LONG") != null) 700 else 60;
        while (ok and f < fmax) : (f += 1) {
            if (init.environ_map.get("QVMREC_RNGCKPT") != null and (f <= 1 or f >= 34 and f <= 36)) std.debug.print("RNGCKPT f={d} 0x5234={x}\n", .{ f, @as(u32, @bitCast(eng.readGlobalInt(0x5234))) });
            if (f == 1 and init.environ_map.get("QVMREC_FRICT") != null) {
                for ([_]usize{ 0x2166c60, 0x2166c64, 0x2166c68, 0x2166ca0, 0x2166ca4 }) |a| {
                    const bits = @as(u32, @bitCast(eng.readGlobalInt(a)));
                    const fv: f32 = @bitCast(bits);
                    std.debug.print("FRICT {x} = {d} (0x{x})\n", .{ a, fv, bits });
                }
            }
            if (init.environ_map.get("QVMREC_RSDUMP") != null and @rem(f, 10) == 0 and f > 33) {
                const cl0 = eng.readGlobalInt(34091368 + 520);
                const b: usize = if (cl0 > 0) @intCast(cl0) else 0;
                std.debug.print("trk f={d} now={d} 4136={d} 4140={d} 4164={d} 4308={d} pm={d}\n", .{ f, eng.clock_ms, eng.readGlobalInt(b + 4136), eng.readGlobalInt(b + 4140), eng.readGlobalInt(b + 4164), eng.readGlobalInt(b + 4308), eng.readGlobalInt(101536 + 4) });
            }
            if (init.environ_map.get("QVMREC_GCLIENT") != null and (f == 34 or f == 37)) {
                var oi: usize = 0;
                while (oi < 1200) : (oi += 1) {
                    const v = eng.readGlobalInt(0x18CA0 + oi * 4);
                    std.debug.print("gc{d} {d}={d}\n", .{ f, oi * 4, v });
                }
            }
            if (init.environ_map.get("QVMREC_RSDUMP") != null and f == 37) {
                const cl = eng.readGlobalInt(34091368 + 520);
                if (cl > 0) {
                    var oi: usize = 0;
                    while (oi < 512) : (oi += 1) {
                        const v = eng.readGlobalInt(@as(usize, @intCast(cl)) + oi * 4);
                        if (v > 1700 and v < 60000) std.debug.print("rsd +{d}={d}\n", .{ oi * 4, v });
                        const w = eng.readGlobalInt(101536 + oi * 4);
                        if (w != 0 and oi > 100) std.debug.print("psd +{d}={d}\n", .{ oi * 4, w });
                    }
                    std.debug.print("rsd now={d}\n", .{eng.clock_ms});
                }
            }
            eng.tick(50);
            interp.frame_ms = eng.clock_ms;
            var dmg_cmd = qvm_engine.UserCmd{};
            if (init.environ_map.get("QVMREC_YAW90") != null) dmg_cmd.angles = .{ 0, 16384, 0 };
            eng.setUsercmd(0, dmg_cmd);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            if (f == 2) {
                if (init.environ_map.get("QVMREC_CVAR1")) |cv1| {
                    const sp = std.mem.indexOfScalar(u8, cv1, '=') orelse 0;
                    if (sp > 0) {
                        var nbuf: [32:0]u8 = undefined;
                        var vbuf: [32:0]u8 = undefined;
                        const nm = std.fmt.bufPrint(&nbuf, "{s}", .{cv1[0..sp]}) catch return;
                        const vl = std.fmt.bufPrint(&vbuf, "{s}", .{cv1[sp + 1 ..]}) catch return;
                        var nb: [32:0]u8 = undefined;
                        @memcpy(nb[0..nm.len], nm);
                        nb[nm.len] = 0;
                        var vb: [32:0]u8 = undefined;
                        @memcpy(vb[0..vl.len], vl);
                        vb[vl.len] = 0;
                        eng.setArgv(&.{ &nb, &vb, "", "" });
                        ok = ok and call(vm, &rec, GAME_CONSOLE_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                    }
                }
            }
            const ct_f: c_int = if (init.environ_map.get("QVMREC_CTF")) |x| std.fmt.parseInt(c_int, x, 0) catch 4 else 4;
            if (f == ct_f and init.environ_map.get("QVMREC_CALLTRACE") != null) {
                harness.interp.enter_instr = std.fmt.parseInt(u32, init.environ_map.get("QVMREC_CALLTRACE").?, 0) catch 175123;
                harness.interp.enter_fn = &callTraceEnter;
            }
            const killf: c_int = if (init.environ_map.get("QVMREC_KILLF")) |kf| (std.fmt.parseInt(c_int, kf, 0) catch 35) else 35;
            if (f == killf) {
                eng.setArgv(&.{ "kill", "", "", "" });
                ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            }
            if (init.environ_map.get("QVMREC_WDIFF") != null) {
                const wa: c_int = if (init.environ_map.get("QVMREC_WA")) |x| std.fmt.parseInt(c_int, x, 0) catch 598 else 598;
                const wb: c_int = if (init.environ_map.get("QVMREC_WB")) |x| std.fmt.parseInt(c_int, x, 0) catch 602 else 602;
                if (f == wa) {
                    harness.interp.store_trace_on = true;
                }
                if (f == wb) harness.interp.store_trace_on = false;
            }
            if (init.environ_map.get("QVMREC_PROBE") != null and f > 8) {
                const client = eng.readGlobalInt(34091368 + 520);
                const cbase: usize = if (client > 0) @intCast(client) else 0;
                std.debug.print("dmgprobe f={d} o=({d:.3},{d:.3},{d:.3}) v=({d:.3},{d:.3},{d:.3}) fl=0x{x} pt={d} ge={d}\n", .{
                    f,
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 20))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 24))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 28))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 32))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 36))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 40))),
                    eng.readGlobalInt(cbase + 12),
                    eng.readGlobalInt(cbase + 16),
                    eng.readGlobalInt(cbase + 68),
                });
            }
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "resp")) {
        // Respawn recon: ctf boot, spawn, suicide at f35, then hold the
        // attack button from f45 — q3 respawns on the attack button when
        // dead, so this records the full death -> respawn-input ->
        // spawn-body sequence (respawnDelay, forcerespawn interplay).
        const ui = "\\name\\Resawner\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        // QVMREC_RESPECT lets us probe which gametype actually honors a
        // per-player respawnDelay in solo: default 8 (gun game), 7 = ctf
        // (wave respawns, verified NOT to fire solo within 12s).
        const rg = init.environ_map.get("QVMREC_RESPECT") orelse "8";
        eng.preSeed("g_gametype", rg);
        if (init.environ_map.get("QVMREC_NOWARM") != null) eng.preSeed("g_warmup", "0");
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        if (init.environ_map.get("QVMREC_NOWARM") != null) {
            eng.setArgv(&.{ "g_warmup", "0", "", "" });
            ok = ok and call(vm, &rec, GAME_CONSOLE_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        if (init.environ_map.get("QVMREC_TL")) |tl| {
            var tlbuf: [8:0]u8 = undefined;
            const tls = std.fmt.bufPrint(&tlbuf, "{s}", .{tl}) catch "1";
            eng.setArgv(&.{ "timelimit", tls, "", "" });
            ok = ok and call(vm, &rec, GAME_CONSOLE_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        eng.setArgv(&.{ "team", "red" });
        ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        var f: c_int = 0;
        while (ok and f < 420) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            // q3 binds respawn to the jump (moveup) edge; press at f50.
            if (f == 50) cmd.upmove = 127;
            eng.setUsercmd(0, cmd);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            if (f == 35) {
                eng.setArgv(&.{ "kill", "", "", "" });
                ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            }
            if (f == 5) {
                eng.setArgv(&.{ "vote", "", "", "" });
                ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            }
            if (f == 6) {
                if (init.environ_map.get("QVMREC_STATE")) |svv| {
                    var sbuf: [8:0]u8 = undefined;
                    const sv = std.fmt.bufPrint(&sbuf, "{s}", .{svv}) catch "9";
                    eng.setArgv(&.{ "state", sv, "", "" });
                    ok = ok and call(vm, &rec, GAME_CONSOLE_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                    eng.setArgv(&.{ "state", sv, "", "" });
                    ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                }
            }
            if (f == 6 and init.environ_map.get("QVMREC_STATUS") != null) {
                const cands = [_][]const u8{ "status", "!status", "g_status", "debugstatus", "matchstatus", "roundstatus", "stat" };
                for (cands) |cn| {
                    eng.setArgv(&.{ cn, "", "", "" });
                    ok = ok and call(vm, &rec, GAME_CONSOLE_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                    eng.setArgv(&.{ cn, "", "", "" });
                    ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                }
            }
            if (f == 6) {
                if (init.environ_map.get("QVMREC_ADDBOT") != null) {
                    var bi: usize = 0;
                    while (bi < 8) : (bi += 1) {
                        eng.setArgv(&.{ "bot_add", "3", "", "" });
                        ok = ok and call(vm, &rec, GAME_CONSOLE_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                    }
                }
                eng.setArgv(&.{ "g_maxrounds", "5", "", "" });
                ok = ok and call(vm, &rec, GAME_CONSOLE_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                eng.setArgv(&.{"spec"});
                ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
                eng.setArgv(&.{ "team", "red" });
                ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            }
            if (init.environ_map.get("QVMREC_PROBE") != null and f > 33) {
                const client = eng.readGlobalInt(34091368 + 520);
                const cbase: usize = if (client > 0) @intCast(client) else 0;
                std.debug.print("rspprobe f={d} o=({d:.3},{d:.3},{d:.3}) v=({d:.3},{d:.3},{d:.3}) fl=0x{x} pt={d} ge={d}\n", .{
                    f,
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 20))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 24))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 28))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 32))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 36))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 40))),
                    eng.readGlobalInt(cbase + 12),
                    eng.readGlobalInt(cbase + 16),
                    eng.readGlobalInt(cbase + 68),
                });
            }
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else if (std.mem.eql(u8, scenario, "rj")) {
        // Rocket jump.  Boots like ctf (gametype 7, live red player),
        // waits for the spawn settle, takes a weapon via the console
        // (QVMREC_GIVE overrides the command words), then looks
        // straight down, jumps and fires.  Exercises the knockback
        // branch of pmove (PMF_TIME_KNOCKBACK friction/accelerate) that
        // no other scenario ever reached.
        const ui = "\\name\\Rocketeer\\team\\red\\model\\athena\\color1\\0\\color0\\0\\excludefx\\0\\rate\\25000\\snaps\\20\\msglevel\\3\\zombietime\\2\\cl_wwwDownload\\0";
        @memcpy(eng.userinfo[0][0..ui.len], ui);
        eng.ui_len[0] = ui.len;
        eng.preSeed("g_gametype", "7");
        ok = ok and call(vm, &rec, GAME_INIT, .{ 0, 999, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_CONNECT, .{ 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 });
        ok = ok and call(vm, &rec, GAME_CLIENT_BEGIN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        eng.setArgv(&.{ "team", "red" });
        ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        // settle the spawn (same profile as ctf through f10)
        var f: c_int = 0;
        while (ok and f < 10) : (f += 1) {
            eng.tick(50);
            eng.setUsercmd(0, qvm_engine.UserCmd{});
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        }
        const gw = init.environ_map.get("QVMREC_GIVE") orelse "give 7";
        var git = std.mem.tokenizeScalar(u8, gw, ' ');
        var gargv: [4][]const u8 = .{ "give", "7", "", "" };
        var gn: usize = 0;
        while (git.next()) |w| : (gn += 1) gargv[gn] = w;
        eng.setArgv(gargv[0..gn]);
        ok = ok and call(vm, &rec, GAME_CLIENT_COMMAND, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        while (ok and f < 30) : (f += 1) {
            eng.tick(50);
            var cmd = qvm_engine.UserCmd{};
            cmd.angles = .{ 8192, 0, 0 }; // pitch straight down
            cmd.buttons = 1; // attack from f10 on
            if (f == 12) cmd.upmove = 127; // hop so the rocket hits the floor near the feet
            if (f >= 13) cmd.upmove = 127; // jump button held
            eng.setUsercmd(0, cmd);
            ok = ok and call(vm, &rec, GAME_CLIENT_THINK, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            ok = ok and call(vm, &rec, GAME_RUN_FRAME, .{ @intCast(f * 50), 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            if (init.environ_map.get("QVMREC_PROBE") != null) {
                const client = eng.readGlobalInt(34091368 + 520);
                const cbase: usize = if (client > 0) @intCast(client) else 0;
                std.debug.print("rjprobe f={d} o=({d:.3},{d:.3},{d:.3}) v=({d:.3},{d:.3},{d:.3}) fl=0x{x} pt={d} ge={d}\n", .{
                    f,
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 20))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 24))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 28))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 32))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 36))),
                    @as(f32, @bitCast(eng.readGlobalInt(cbase + 40))),
                    eng.readGlobalInt(cbase + 12),
                    eng.readGlobalInt(cbase + 16),
                    eng.readGlobalInt(cbase + 68),
                });
            }
            if (init.environ_map.get("QVMREC_GEDUMP")) |gd| {
                // Raw hexdump of one gentity (int + float readings per word)
                // to pin down currentOrigin/mins/maxs field offsets.
                if (f == 15) {
                    if (std.mem.eql(u8, gd, "scan")) {
                        // Each gentity slot (globals+4920, stride 880) starts
                        // with a heap pointer; scan each block for the live
                        // player's float origin (-856,-384) to pin the layout.
                        var i: usize = 0;
                        while (i < 1400) : (i += 1) {
                            const paddr = eng.readGlobalInt(34091368 + 4920 + i * 880);
                            if (paddr <= 0x1000 or paddr >= 0x4000000) continue;
                            const pu: usize = @intCast(paddr);
                            var w: usize = 0;
                            while (w < 1584) : (w += 1) {
                                const v = eng.readGlobalInt(pu + w * 4);
                                const fx: f32 = @bitCast(v);
                                if (fx > -856.01 and fx < -855.99) {
                                    const n = eng.readGlobalInt(pu + w * 4 + 4);
                                    const g: f32 = @bitCast(n);
                                    if (g > -384.01 and g < -383.99) {
                                        std.debug.print("HIT ent={d} block=0x{x} off={d} z={d:.3}\n", .{ i, pu, w * 4, @as(f32, @bitCast(eng.readGlobalInt(pu + w * 4 + 8))) });
                                    }
                                }
                            }
                        }
                    } else if (std.mem.eql(u8, gd, "globals")) {
                        // Dump the globals region; pointer-looking words are
                        // candidate gentities/gclientMap_t bases.
                        var g: usize = 0;
                        while (g < 32768) : (g += 4) {
                            const v = eng.readGlobalInt(34091368 + g);
                            const u: u32 = @bitCast(v);
                            if (u & 15 == 0 and ((u > 0x20000 and u < 0x300000) or (u > 0x1000000 and u < 0x4000000))) {
                                std.debug.print("GLOB+{d} -> 0x{x}\n", .{ g, u });
                            }
                        }
                    } else {
                        const idx = std.fmt.parseInt(usize, gd, 0) catch 1023;
                        const base: usize = 34091368 + idx * 880;
                        var w: usize = 0;
                        while (w < 220) : (w += 1) {
                            const v = eng.readGlobalInt(base + w * 4);
                            const fv: f32 = @bitCast(v);
                            std.debug.print("GE{d}+{d:>3} 0x{x:0>8} {d:.4}\n", .{ idx, w * 4, @as(u32, @bitCast(v)), fv });
                        }
                    }
                }
            }
        }
        _ = call(vm, &rec, GAME_SHUTDOWN, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    } else {
        std.debug.print("qvmrec: unknown scenario '{s}'\n", .{scenario});
        return error.UnknownScenario;
    }

    std.debug.print("qvmrec: wrote {d} lines to {s} (scenario {s})\n", .{ rec.seq, out_path, if (ok) "completed" else "stopped on error" });
    // QVMREC_FIND=<float> locates a data-segment field by a value that is known to be present
    // at the end of the run (the firingrange `fire` player's origin.y is 696.0 throughout) and
    // prints its neighbourhood as floats, which is how ps.viewangles gets found rather than
    // guessed.  See VM_LocateAndDump in src/vm/interp.zig for why scanning beats remembering an
    // offset: the offsets that appear in these notes belong to whatever build was current when
    // they were written down.
    if (init.environ_map.get("QVMREC_FIND")) |v| {
        const want_f: f32 = std.fmt.parseFloat(f32, v) catch 0.0;
        const range: i32 = if (init.environ_map.get("QVMREC_FIND_RANGE")) |r|
            std.fmt.parseInt(i32, r, 10) catch 160
        else
            160;
        VM_LocateAndDump(vm, @bitCast(@as(u32, @bitCast(want_f))), range, range);
    }
    // QVMREC_DUMPCLIENT=<words>: dump the local player's gclient_t/playerState_t as floats.
    // `ent->client` is reached as g_entities[0]+520 (the same route QVMREC_PROBE uses) and
    // ps.origin sits at client+20, so this walks the struct that holds everything the fire path
    // can read.  Used to look for a per-shot accumulator (weapon kick) after establishing that
    // the shot path makes no RNG calls before its trace and that no float in the aim range is
    // stored near the origin.
    if (init.environ_map.get("QVMREC_DUMPCLIENT")) |dv| {
        const words: usize = std.fmt.parseInt(usize, dv, 10) catch 1024;
        const client: i32 = eng.readGlobalInt(34091368 + 520);
        std.debug.print("DUMPCLIENT client={x} ({d}) words={d}\n", .{
            @as(u32, @bitCast(client)), client, words,
        });
        if (client > 0) {
            const base: usize = @intCast(client);
            var w: usize = 0;
            while (w < words) : (w += 1) {
                const raw: u32 = @bitCast(eng.readGlobalInt(base + w * 4));
                const fv: f32 = @bitCast(raw);
                const as_int: i32 = @bitCast(raw);
                const interesting = fv == fv and @abs(fv) > 0.001 and @abs(fv) < 100000.0;
                if (interesting) {
                    std.debug.print("  +{d:>4} (0x{x:>3}): {x:>10} f={d:>15.6} i={d}\n", .{
                        w * 4, w * 4, raw, fv, as_int,
                    });
                } else if (as_int != 0) {
                    std.debug.print("  +{d:>4} (0x{x:>3}): {x:>10}                    i={d}\n", .{
                        w * 4, w * 4, raw, as_int,
                    });
                }
            }
        }
    }
    file_writer.end() catch {};
}

/// Tokenize a Q3 BSP's LUMP_ENTITIES (lump 0) the way COM_Parse does:
/// whitespace-separated tokens with quoted strings kept intact, braces as
/// standalone tokens.  trap_GetEntityToken hands the game ONE token per
/// call, so the whole lump becomes a flat token stream.
fn parseEntityLump(io: std.Io, gpa: std.mem.Allocator, bsp_path: []const u8) ![]const []const u8 {
    const bsp = try std.Io.Dir.cwd().readFileAlloc(io, bsp_path, gpa, .limited(1 << 24));
    // header: ident(4) version(4) then 18 lumps of (offset:i32, length:i32)
    const off = std.mem.readInt(i32, bsp[8..12], .little);
    const len = std.mem.readInt(i32, bsp[12..16], .little);
    var text = bsp[@intCast(off)..@intCast(off + len)];
    // The lump is a NUL-terminated C string; COM_Parse stops at the NUL,
    // so trim it off rather than emitting it as a trailing token.
    if (std.mem.indexOfScalar(u8, text, 0)) |z| text = text[0..z];

    var list = std.ArrayList([]const u8).empty;
    var i: usize = 0;
    while (i < text.len) {
        // skip whitespace
        while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
        if (i >= text.len) break;
        const start = i;
        if (text[i] == '"') {
            // quoted token: consume through the closing quote, then drop
            // the quotes (COM_Parse returns the inner string unquoted).
            i += 1;
            const qstart = i;
            while (i < text.len and text[i] != '"') i += 1;
            const qend = i;
            if (i < text.len) i += 1; // include closing quote
            try list.append(gpa, text[qstart..qend]);
            continue;
        } else if (text[i] == '{' or text[i] == '}') {
            i += 1; // brace is its own token
        } else {
            while (i < text.len and !std.ascii.isWhitespace(text[i]) and text[i] != '{' and text[i] != '}') i += 1;
        }
        try list.append(gpa, text[start..i]);
    }
    return list.toOwnedSlice(gpa);
}

/// callVmMain wrapper returning false when the call raised a Com_Error.
fn call(vm: *Vm, rec: *Recorder, callnum: c_int, a: [10]c_int) bool {
    return callVmMain(vm, rec, callnum, a) >= 0;
}
