//! Grey-box engine shim — runs the REAL qagame QVM under a recorder.
//!
//! This is the oracle side of the trace-driven differential port (phase 1).
//! The QVM's every trap call arrives here as `fn(args: [*]const isize) isize`
//! (args[0] = trap number), fully inspectable.  The shim:
//!
//!   * implements the core G_* traps deterministically (cvars, config
//!     strings, userinfo, argv, usercmds, virtual clock, FS, trace via
//!     the native collision module, entity link tracking),
//!   * logs every call — name, decoded args, return value — into a
//!     fixed-buffer `Recorder` for later diffing against the native
//!     Zig module's behavior,
//!   * stubs botlib (200+) and unmapped traps with a logged zero.
//!
//! No real time, no network: scenarios drive everything through the
//! setter API (`setArgv`, `setUsercmd`, `tick`).  Collision answers come
//! from the same native `cm` the standalone module uses, so a trace of
//! the real QVM validates our collision + the game's use of it.
//!
//! NOT linked into the shipping engine — this is test/recording tooling.

const std = @import("std");
const trap_names = @import("trap_names");
const t = @import("vm_harness").types;
const vmargs = @import("vm_harness").args;
const pmove = @import("pmove");
const worldtrace = @import("worldtrace");

const zero_mat = [9]f32{ 0, 0, 0, 0, 0, 0, 0, 0, 0 };

/// Set by the recorder (tools/qvmrec) to read the bytecode pc that issued
/// the current trap, so struct dumps can be tied to a disassembly line.
/// Left null when there is no interpreter in the process -- notably the
/// native side of qvmdiff, which links this shim without `interp` and has
/// no provider for the interpreter's externs.
/// Debug-only clock mirror: the driver installs this so the interpreter's watchpoint and
/// call traces can stamp their lines with the current game clock.  A sink rather than a
/// direct reference because qvm_engine must not pull src/vm/interp.zig into every binary
/// that links it — qvmdiff has no definition for vm_debugLevel, which interp needs, so a
/// link-time dependency here breaks that build.
pub var clock_sink: ?*const fn (i64) void = null;

pub var read_pc_hook: ?*const fn () callconv(.c) u32 = null;

/// Set by qvmdiff's native side to mirror the real engine's link-side
/// bookkeeping: SV_LinkEntity/SV_UnlinkEntity set `r.linked` (and bump
/// `r.linkcount`) inside the engine, but this shim is entity-layout
/// agnostic, so it just reports the entity number and the new state here.
/// The QVM/oracle side leaves it null -- masked pointers make any write
/// here meaningless anyway.
pub var link_notify: ?*const fn (num: i32, linked: bool) callconv(.c) void = null;

/// Pack an f32 into the isize arg slot the QVM uses for float bits.
fn fbits(f: f32) isize {
    const bits: i32 = @bitCast(f);
    return @as(isize, bits);
}

/// Unpack an f32 from a returned isize arg slot.
fn fval(v: isize) f32 {
    return @bitCast(@as(i32, @truncate(v)));
}

/// Re-export the shim's bundled worldtrace so a host (tools/qvmrec) sets
/// the SAME clip map the trap handlers trace against, rather than a
/// second copy of the module.
pub const world = worldtrace;

const Vm = t.Vm;

/// Resolve a trap's number from the generated name table at comptime.
fn trapNum(comptime name: []const u8) i32 {
    return comptime blk: {
        for (trap_names.traps) |tn| {
            if (std.mem.eql(u8, tn.name, name)) break :blk tn.num;
        }
        @compileError("unknown trap: " ++ name);
    };
}

// ---------------------------------------------------------------------------
// Recorder — append-only line log, fixed buffer (no allocation in hot path).
// ---------------------------------------------------------------------------

pub const Recorder = struct {
    buf: []u8,
    len: usize = 0,
    seq: usize = 0,
    overflow: bool = false,
    /// When set, lines stream through this writer (unbounded) instead of
    /// the fixed buffer.  The recorder tool uses this; unit tests leave it
    /// null and read the buffer back with `text()`.
    writer: ?*std.Io.File.Writer = null,

    pub fn line(self: *Recorder, comptime fmt: []const u8, args: anytype) void {
        self.seq += 1;
        if (self.writer) |w| {
            std.Io.Writer.print(&w.interface, fmt ++ "\n", args) catch {
                self.overflow = true;
            };
            return;
        }
        if (self.len >= self.buf.len) {
            self.overflow = true;
            return;
        }
        const s = std.fmt.bufPrint(self.buf[self.len..], fmt ++ "\n", args) catch {
            self.overflow = true;
            return;
        };
        self.len += s.len;
    }

    pub fn text(self: *const Recorder) []const u8 {
        return self.buf[0..self.len];
    }
};

// ---------------------------------------------------------------------------
// Engine state.
// ---------------------------------------------------------------------------

pub const MAX_CVARS: usize = 512;
pub const MAX_CONFIGSTRINGS: usize = 1024;
pub const CS_SIZE: usize = 1024;
pub const MAX_CLIENTS: usize = 16;
pub const MAX_FILES: usize = 64;

const OpenFile = struct {
    f: ?std.Io.File = null,
    pos: u64 = 0,
};
pub const MAX_INFO_STRING: usize = 1024;
pub const BIG_INFO_STRING: usize = 8192;

/// `vmCvar_t` field offsets (q_shared.h:820): handle, modcount, value, integer, string[256].
const VMCVAR_SIZE: usize = 272;

/// `usercmd_t` mirror (q_shared.h:1098) — 24 bytes.
pub const UserCmd = extern struct {
    serverTime: i32 = 0,
    angles: [3]i32 = .{ 0, 0, 0 },
    buttons: i32 = 0,
    weapon: u8 = 0,
    forwardmove: i8 = 0,
    rightmove: i8 = 0,
    upmove: i8 = 0,
};

const Cvar = struct {
    name: [64]u8 = undefined,
    nlen: usize = 0,
    vstr: [256]u8 = undefined,
    slen: usize = 0,
    value: f32 = 0,
    integer: i32 = 0,
    flags: i32 = 0,
    modcount: i32 = 0,
    /// Set by `Engine.preSeed`.  Mirrors the real engine, where a value
    /// already present from the config file wins over the module's
    /// registration default.
    preseeded: bool = false,
};

pub const Engine = struct {
    vm: *Vm = undefined,
    rec: *Recorder = undefined,
    /// One-shot diagnostic: dump the pmove context struct the first time a
    /// trace is issued, so the QVM's field offsets can be mapped by value
    /// instead of guessed.  Set with QVMREC_DUMP=1.
    dump_pmove: bool = false,
    dump_vsqrt: bool = false,
    link_pc: bool = false,
    /// When set (>=0), every G_SET_CONFIGSTRING for this cs number prints
    /// the calling VM pc, to pin down state-machine writers like cs[1007].
    cs_pc_watch: i32 = -1,
    cvar_glob_watch: []const u8 = "",
    team_scan: bool = false,
    scan_target: i32 = 0x4207f79d,
    scan_trace_pc: u32 = 0xFFFF_FFFF,
    link_es: u8 = 0,
    link_es_lo: i32 = 400,
    link_es_hi: i32 = 420,
    /// How many words of the linked entity to dump (QVMREC_LINKES third field).
    /// 128 covers a whole sharedEntity_t (516 bytes) plus the gentity head.
    link_es_words: usize = 20,
    dump_trace_n: usize = 0,
    /// Inclusive trace window for `dumpPmoveStruct` (see `hTrace`).
    dump_from: usize = 1,
    dump_to: usize = 25,
    clock_ms: i64 = 0,
    error_flag: bool = false,
    error_text: [256]u8 = undefined,
    error_len: usize = 0,

    cvars: [MAX_CVARS]Cvar = undefined,
    ncvars: usize = 0,

    cs: [MAX_CONFIGSTRINGS][CS_SIZE]u8 = undefined,
    cs_len: [MAX_CONFIGSTRINGS]usize = @splat(0),

    userinfo: [MAX_CLIENTS][MAX_INFO_STRING]u8 = undefined,
    ui_len: [MAX_CLIENTS]usize = @splat(0),
    serverinfo: [BIG_INFO_STRING]u8 = undefined,
    si_len: usize = 0,

    argv: [16][256]u8 = undefined,
    argc: usize = 0,

    usercmds: [MAX_CLIENTS]UserCmd = @splat(.{}),

    links: usize = 0,
    unlinks: usize = 0,

    // -- filesystem (phase 2: the game reads map/config files at boot) --
    /// Io context supplied by the host (recorder).  Null in unit tests.
    io: ?std.Io = null,
    /// Root directory the game's qpaths resolve against.
    fs_root: []const u8 = "extracted/pk3",
    files: [MAX_FILES]OpenFile = @splat(.{}),
    /// Entity token stream fed to G_GET_ENTITY_TOKEN (the map's entity
    /// lump, split into "{key value}\n" lines).  Empty = no entities.
    entity_tokens: []const []const u8 = &.{},
    entity_index: usize = 0,

    // -- scenario control ---------------------------------------------------

    /// Walk the `CONST 0x2166ca0; LOAD4; LOAD4` chain the step-slide
    /// bytecode uses and dump every offset it touches, with int and float
    /// readings, so the QVM struct layout is established by value rather
    /// than guessed.  X is the pmove_t (mins/maxs/trace-fn live on it);
    /// Y = *X is the playerState_t (origin lives on it).
    fn dumpPmoveStruct(self: *Engine) void {
        const mask: usize = @intCast(self.vm.dataMask);
        const img: [*]align(1) i32 = @ptrCast(self.vm.dataBase.?);
        const X = img[(0x2166ca0 & mask) / 4];
        const Y = img[(@as(usize, @as(u32, @bitCast(X))) & mask) / 4];
        self.rec.line("    --- pmove context dump ---", .{});
        self.rec.line("    X (pmove_t) = {x}   Y (playerState) = {x}", .{
            @as(u32, @bitCast(X)), @as(u32, @bitCast(Y)),
        });
        // The step-slide probe direction reads two bare globals, not pmove
        // fields: 0x2166c14 / 0x2166c18 (z forced to 0).  Dump them next
        // to the player's own origin/velocity/viewangles so the identity of
        // that vector stops being guesswork.
        {
            const g14 = img[(0x2166c14 & mask) / 4];
            const g18 = img[(0x2166c18 & mask) / 4];
            const f14: f32 = @bitCast(g14);
            const f18: f32 = @bitCast(g18);
            const b60: f32 = @bitCast(img[(0x2166c60 & mask) / 4]);
            const b64: f32 = @bitCast(img[(0x2166c64 & mask) / 4]);
            const b68: f32 = @bitCast(img[(0x2166c68 & mask) / 4]);
            self.rec.line("    probe globals 0x2166c14={d:.4} 0x2166c18={d:.4} angle={d:.2}   c60vec=({d:.4},{d:.4},{d:.4})", .{
                f14, f18, std.math.atan2(f18, f14) * 180.0 / std.math.pi,
                b60, b64, b68,
            });
            const ox: f32 = @bitCast(img[(@as(usize, @as(u32, @bitCast(Y + 20))) & mask) / 4]);
            const oy: f32 = @bitCast(img[(@as(usize, @as(u32, @bitCast(Y + 24))) & mask) / 4]);
            const vx: f32 = @bitCast(img[(@as(usize, @as(u32, @bitCast(Y + 32))) & mask) / 4]);
            const vy: f32 = @bitCast(img[(@as(usize, @as(u32, @bitCast(Y + 36))) & mask) / 4]);
            self.rec.line("    Y+20/24 origin=({d:.5},{d:.5}) angle={d:.2}   Y+32/36 vel=({d:.5},{d:.5}) angle={d:.2}", .{
                ox, oy, std.math.atan2(oy, ox) * 180.0 / std.math.pi,
                vx, vy, std.math.atan2(vy, vx) * 180.0 / std.math.pi,
            });
        }
        var i: i32 = 0;
        while (i <= 232) : (i += 4) {
            const v = img[(@as(usize, @as(u32, @bitCast(Y + i))) & mask) / 4];
            const f: f32 = @bitCast(v);
            self.rec.line("      Y+{d:<4} = {d:>12}  0x{x:>8}  f={d:.4}", .{ i, v, @as(u32, @bitCast(v)), f });
        }
        i = 0;
        while (i <= 232) : (i += 4) {
            const v = img[(@as(usize, @as(u32, @bitCast(X + i))) & mask) / 4];
            const f: f32 = @bitCast(v);
            self.rec.line("      X+{d:<4} = {d:>12}  0x{x:>8}  f={d:.4}", .{ i, v, @as(u32, @bitCast(v)), f });
        }
        // func42838 stuck-check gate fields (beyond the 232 window above).
        {
            const y440 = img[(@as(usize, @as(u32, @bitCast(Y + 440))) & mask) / 4];
            const thr = img[(0x207cbb4 & mask) / 4];
            const g_c40 = img[(0x2166c40 & mask) / 4];
            const y220 = img[(@as(usize, @as(u32, @bitCast(Y + 220))) & mask) / 4];
            self.rec.line("      Y+440 = {d}  0x{x}  f={d:.4}   global[207cbb4] = {d} 0x{x} f={d:.4}   global[2166c40]={d}  Y+220&1024={d}  Y+220={d} 0x{x}", .{
                y440,                     @as(u32, @bitCast(y440)), @as(f32, @bitCast(y440)),
                thr,                      @as(u32, @bitCast(thr)),  @as(f32, @bitCast(thr)),
                g_c40,                    (y220 & 1024) >> 10,      y220,
                @as(u32, @bitCast(y220)),
            });
        }
    }

    pub fn setArgv(self: *Engine, args: []const []const u8) void {
        self.argc = @min(args.len, self.argv.len);
        for (args[0..self.argc], 0..) |a, i| {
            const n = @min(a.len, self.argv[i].len - 1);
            @memcpy(self.argv[i][0..n], a[0..n]);
            self.argv[i][n] = 0;
        }
    }

    pub fn setUsercmd(self: *Engine, cn: usize, cmd: UserCmd) void {
        self.usercmds[cn] = cmd;
    }

    pub fn tick(self: *Engine, ms: i64) void {
        self.clock_ms += ms;
    }

    /// Read a raw int from the VM data segment (debug: session accumulators).
    /// Replay func2344's filter (`gentity+532 != 0 && +612 != 0 &&
    /// +552 & 1024`) over the entity array and print every survivor.
    /// Scan client 0's gclient_t for a magic float word (QVMREC_ENTER scan).
    pub fn scanAngles(self: *Engine) void {
        const target: u32 = @intCast(self.scan_target);
        const client = self.readGlobalInt(34091368 + 520);
        if (client <= 0) return;
        const cbase: usize = @intCast(client);
        self.rec.line("    CLBASE {x} (ps origin {x}+20, velocity {x}+32)", .{ cbase, cbase, cbase });
        var off: usize = 0;
        while (off < 4400) : (off += 4) {
            const w: u32 = @bitCast(self.readGlobalInt(cbase + off));
            if (w == target) {
                self.rec.line("    SCAN cl+{d} = {x}", .{ off, w });
            }
        }
        // also the gentity itself
        var oe: usize = 0;
        while (oe < 880) : (oe += 4) {
            const w2: u32 = @bitCast(self.readGlobalInt(34091368 + oe));
            if (w2 == target) self.rec.line("    SCAN ent+{d} = {x}", .{ oe, w2 });
        }
    }

    /// Snapshot at func2344 ENTRY (before its scan sets visit bits):
    /// every entity with a team string, its contents bit and bytes.
    pub fn teamScanEntry(self: *Engine) void {
        var n: i32 = 0;
        var i: i32 = 1;
        while (i < 1024) : (i += 1) {
            const e: usize = @intCast(34091368 + i * 880);
            const p612 = self.readGlobalInt(e + 612);
            if (p612 == 0) continue;
            var buf: [32]u8 = undefined;
            var l: usize = 0;
            const pp: usize = @intCast(p612);
            while (l < 16) : (l += 1) {
                const c = self.readByte(pp + l);
                if (c == 0) break;
                buf[l] = c;
            }
            self.rec.line("    ENTRY idx {d} 532={d} 552={d} team=\"{s}\"", .{ i, self.readGlobalInt(e + 532), self.readGlobalInt(e + 552), buf[0..l] });
            n += 1;
        }
        self.rec.line("    ENTRY total={d}", .{n});
    }

    pub fn dumpTeamScan(self: *Engine, call: i32) void {
        const ents: i32 = self.readGlobalInt(34992508); // numEntities global
        self.rec.line("    TEAMSCAN num_entities={d}", .{ents});
        var i: i32 = 1;
        var n: i32 = 0;
        while (i < ents and i < 1024) : (i += 1) {
            const e: usize = @intCast(34091368 + i * 880);
            const f532 = self.readGlobalInt(e + 532);
            const p612 = self.readGlobalInt(e + 612);
            const f552 = self.readGlobalInt(e + 552);
            if (f532 != 0 and p612 != 0 and (f552 & 1024) == 0) {
                const team = self.str(call, @intCast(p612));
                const snum = self.readGlobalInt(e);
                const etype = self.readGlobalInt(e + 4);
                var hxe: [40]u8 = undefined;
                const pue: usize = @intCast(p612);
                for (0..8) |k| _ = std.fmt.bufPrint(hxe[k * 4 ..], "{x:0>2} ", .{self.readByte(pue + k)}) catch {};
                self.rec.line("      ent {d} (idx {d}) type={d} 532={d} 552={d} team=\"{s}\" ptr={d} hex={s}", .{ snum, i, etype, f532, f552, team, p612, hxe });
                n += 1;
            }
        }
        self.rec.line("    TEAMSCAN counted={d}", .{n});
        // Simulate func2344 exactly: chain heads = teams, visited bit 1024.
        var visited: [1024]bool = @splat(false);
        var heads: i32 = 0;
        var matches: i32 = 0;
        var a: i32 = 1;
        while (a < ents and a < 1024) : (a += 1) {
            const ea: usize = @intCast(34091368 + a * 880);
            if (self.readGlobalInt(ea + 532) == 0) continue;
            if (self.readGlobalInt(ea + 612) == 0) continue;
            if ((self.readGlobalInt(ea + 552) & 1024) != 0 or visited[@intCast(a)]) continue;
            heads += 1;
            const ha = self.readGlobalInt(ea + 612);
            const sa = self.str(call, @intCast(ha));
            var hx: [40]u8 = undefined;
            const hp: usize = @intCast(ha);
            for (0..8) |k| _ = std.fmt.bufPrint(hx[k * 4 ..], "{x:0>2} ", .{self.readByte(hp + k)}) catch {};
            self.rec.line("      HEAD idx {d} team=\"{s}\" ptr={d} hex={s}", .{ a, sa, ha, hx });
            var b: i32 = a + 1;
            while (b < ents and b < 1024) : (b += 1) {
                const eb: usize = @intCast(34091368 + b * 880);
                if (self.readGlobalInt(eb + 532) == 0) continue;
                if (self.readGlobalInt(eb + 612) == 0) continue;
                if ((self.readGlobalInt(eb + 552) & 1024) != 0 or visited[@intCast(b)]) continue;
                const pb = self.readGlobalInt(eb + 612);
                const sb = self.str(call, @intCast(pb));
                if (b < a + 6 or a < 30) {
                    var hb: [40]u8 = undefined;
                    const pbu: usize = @intCast(pb);
                    for (0..8) |k| _ = std.fmt.bufPrint(hb[k * 4 ..], "{x:0>2} ", .{self.readByte(pbu + k)}) catch {};
                    self.rec.line("      next idx {d} ptr={d} s={s} hex={s}", .{ b, pb, sb, hb });
                }
                if (std.mem.eql(u8, sa, sb)) {
                    visited[@intCast(b)] = true;
                    matches += 1;
                }
            }
        }
        self.rec.line("    SIM teams={d} entities={d}", .{ heads, heads + matches });
        // Read the chains the QVM itself built: +732 = prev/head pointer,
        // +728 = next.  Which head does each of the 96 report?
        var ck: i32 = 1;
        while (ck < ents and ck < 1024) : (ck += 1) {
            const e2: usize = @intCast(34091368 + ck * 880);
            const p2v = self.readGlobalInt(e2 + 612);
            if (p2v == 0) continue;
            const prev = self.readGlobalInt(e2 + 732);
            const head_idx: i32 = if (prev >= 34091368) @divTrunc(prev - 34091368, 880) else -1;
            const nxt = self.readGlobalInt(e2 + 728);
            const next_idx: i32 = if (nxt >= 34091368) @divTrunc(nxt - 34091368, 880) else -1;
            self.rec.line("    CHAIN idx {d} prev={d} next={d} 552={d}", .{ ck, head_idx, next_idx, self.readGlobalInt(e2 + 552) });
        }
    }

    fn readByte(self: *Engine, addr: usize) u8 {
        const mask: usize = @intCast(self.vm.dataMask);
        const b: [*]u8 = @ptrCast(self.vm.dataBase.?);
        return b[addr & mask];
    }

    pub fn readGlobalInt(self: *Engine, addr: usize) i32 {
        const mask: usize = @intCast(self.vm.dataMask);
        const im: [*]align(1) i32 = @ptrCast(self.vm.dataBase.?);
        return im[(addr & mask) / 4];
    }

    pub fn writeGlobalInt(self: *Engine, addr: usize, v: i32) void {
        const mask: usize = @intCast(self.vm.dataMask);
        const im: [*]align(1) i32 = @ptrCast(self.vm.dataBase.?);
        im[(addr & mask) / 4] = v;
    }

    /// Seed a cvar before the game module registers it, the way a value in
    /// the engine's config file behaves: `G_CVAR_REGISTER` will keep this
    /// value instead of applying the module's default.  Needed to reach
    /// game states that the default configuration never enters — e.g.
    /// `g_gametype` must be Jump before `g_stamina` may be turned on.
    pub fn preSeed(self: *Engine, name: []const u8, value: []const u8) void {
        const idx = self.findCvar(name) orelse blk: {
            if (self.ncvars >= MAX_CVARS) return;
            const i = self.ncvars;
            self.ncvars += 1;
            const cv = &self.cvars[i];
            cv.* = .{ .name = undefined, .nlen = 0, .vstr = undefined, .slen = 0, .value = 0, .integer = 0, .flags = 0, .modcount = 0, .preseeded = true };
            cv.nlen = @min(name.len, 63);
            @memcpy(cv.name[0..cv.nlen], name[0..cv.nlen]);
            cv.name[cv.nlen] = 0;
            break :blk i;
        };
        self.cvars[idx].preseeded = true;
        setCvarValue(&self.cvars[idx], value);
    }

    /// Force a cvar's value from the scenario driver so mechanics that are
    /// dormant at their default become observable (e.g. `g_stamina 1`).
    /// Must be called after GAME_INIT has registered the cvar; returns
    /// false when the name is unknown.  Bumps `modcount` so the game's
    /// G_CVAR_UPDATE loop sees it as changed.
    pub fn setCvar(self: *Engine, name: []const u8, value: []const u8) bool {
        const idx = self.findCvar(name) orelse return false;
        setCvarValue(&self.cvars[idx], value);
        self.cvars[idx].modcount += 1;
        return true;
    }

    // -- VM memory helpers --------------------------------------------------

    fn pokeInt(self: *Engine, call: i32, addr: isize, v: i32) void {
        const p: *i32 = @ptrCast(@alignCast(vmargs.block(self.vm, call, addr, 4) orelse return));
        p.* = v;
    }

    fn pokeFloat(self: *Engine, call: i32, addr: isize, v: f32) void {
        const p: *f32 = @ptrCast(@alignCast(vmargs.block(self.vm, call, addr, 4) orelse return));
        p.* = v;
    }

    fn peekInt(self: *Engine, call: i32, addr: isize) i32 {
        const blk = vmargs.block(self.vm, call, addr, 4) orelse return 0;
        // The game passes vmCvar_t* pointers that are 4-aligned within the
        // data segment; a non-aligned value means a corrupted handle, which
        // we surface as a drop rather than an alignment panic.
        if (@intFromPtr(blk) % 4 != 0) return 0;
        const p: *align(4) const i32 = @ptrCast(@alignCast(blk));
        return p.*;
    }

    fn peekFloat(self: *Engine, call: i32, addr: isize) f32 {
        const p: *const f32 = @ptrCast(@alignCast(vmargs.block(self.vm, call, addr, 4) orelse return 0));
        return p.*;
    }

    fn peekVec3(self: *Engine, call: i32, addr: isize) [3]f32 {
        const p: [*]const f32 = @ptrCast(@alignCast(vmargs.block(self.vm, call, addr, 12) orelse return .{ 0, 0, 0 }));
        return .{ p[0], p[1], p[2] };
    }

    fn str(self: *Engine, call: i32, addr: isize) []const u8 {
        const p = vmargs.string(self.vm, call, addr) orelse return "";
        return std.mem.sliceTo(p, 0);
    }

    // -- cvar store ---------------------------------------------------------

    fn findCvar(self: *Engine, name: []const u8) ?usize {
        for (self.cvars[0..self.ncvars], 0..) |cv, i| {
            if (std.mem.eql(u8, cv.name[0..cv.nlen], name)) return i;
        }
        return null;
    }

    fn setCvarValue(cv: *Cvar, value: []const u8) void {
        cv.slen = @min(value.len, cv.vstr.len - 1);
        @memcpy(cv.vstr[0..cv.slen], value[0..cv.slen]);
        cv.vstr[cv.slen] = 0;
        cv.value = std.fmt.parseFloat(f32, value) catch 0;
        cv.integer = @intFromFloat(@trunc(cv.value));
    }

    /// Flatten a game-supplied string onto one record line.
    ///
    /// The game's messages arrive pre-quoted and newline-terminated — the give
    /// refusal is literally `print "Cheats are not enabled on this server.\n"` —
    /// and writing that raw puts everything after the newline on its own line,
    /// where the trace parser drops it as a stray record.  The diff then compares
    /// only up to the first newline, and a port whose payload is missing the
    /// closing quote and terminator looks identical.  Escaping keeps the whole
    /// payload inside one annotation, so the comparison is the whole payload.
    fn oneLine(out: []u8, s: []const u8) []const u8 {
        var n: usize = 0;
        for (s) |ch| {
            const esc: []const u8 = switch (ch) {
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                else => null,
            } orelse {
                if (ch < 0x20 or n + 1 > out.len) break;
                out[n] = ch;
                n += 1;
                continue;
            };
            if (n + esc.len > out.len) break;
            @memcpy(out[n..][0..esc.len], esc);
            n += esc.len;
        }
        return out[0..n];
    }

    fn writeVmCvar(self: *Engine, call: i32, vmcvar_addr: isize, idx: usize) void {
        const cv = &self.cvars[idx];
        self.pokeInt(call, vmcvar_addr, @intCast(idx + 1)); // handle
        self.pokeInt(call, vmcvar_addr + 4, cv.modcount);
        self.pokeFloat(call, vmcvar_addr + 8, cv.value);
        self.pokeInt(call, vmcvar_addr + 12, cv.integer);
        // string[256] at offset 16
        const dst: [*]u8 = @ptrCast(@alignCast(vmargs.block(self.vm, call, vmcvar_addr + 16, 256) orelse return));
        @memcpy(dst[0..cv.slen], cv.vstr[0..cv.slen]);
        dst[cv.slen] = 0;
    }

    // -- configstrings ------------------------------------------------------

    fn setConfigstring(self: *Engine, num: usize, s: []const u8) void {
        const n = @min(s.len, CS_SIZE - 1);
        @memcpy(self.cs[num][0..n], s[0..n]);
        self.cs[num][n] = 0;
        self.cs_len[num] = n;
    }

    fn copyOut(self: *Engine, call: i32, addr: isize, size: isize, s: []const u8) void {
        if (addr == 0 or size <= 0) return;
        const dst: [*]u8 = @ptrCast(vmargs.block(self.vm, call, addr, size) orelse return);
        const n = @min(s.len, @as(usize, @intCast(size)) - 1);
        @memcpy(dst[0..n], s[0..n]);
        dst[n] = 0;
    }

    // -- trap handlers ------------------------------------------------------

    fn hCvarRegister(self: *Engine, args: [*]const isize) isize {
        const name = self.str(trapNum("G_CVAR_REGISTER"), args[2]);
        const default = self.str(trapNum("G_CVAR_REGISTER"), args[3]);
        const flags: i32 = @truncate(args[4]);
        self.rec.line("    cvar: {s} = \"{s}\" flags={d}", .{ name, default, flags });
        if (self.cvar_glob_watch.len != 0 and (std.mem.eql(u8, self.cvar_glob_watch, "*") or std.mem.eql(u8, name, self.cvar_glob_watch))) {
            std.debug.print("CVARGLOB {s} handle@{x}\n", .{ name, @as(u32, @bitCast(@as(i32, @truncate(args[1])))) });
        }
        const idx = self.findCvar(name) orelse blk: {
            if (self.ncvars >= MAX_CVARS) return 0;
            const i = self.ncvars;
            self.ncvars += 1;
            const cv = &self.cvars[i];
            cv.* = .{ .name = undefined, .nlen = 0, .vstr = undefined, .slen = 0, .value = 0, .integer = 0, .flags = 0, .modcount = 0 };
            cv.nlen = @min(name.len, 63);
            @memcpy(cv.name[0..cv.nlen], name[0..cv.nlen]);
            cv.name[cv.nlen] = 0;
            break :blk i;
        };
        self.cvars[idx].flags = flags;
        // A value pre-seeded by the scenario (standing in for the engine's
        // config file) outranks the module's registration default.
        if (self.cvars[idx].preseeded) {
            self.writeVmCvar(trapNum("G_CVAR_REGISTER"), args[1], idx);
        } else {
            setCvarValue(&self.cvars[idx], default);
            self.writeVmCvar(trapNum("G_CVAR_REGISTER"), args[1], idx);
        }
        return 0;
    }

    fn hCvarUpdate(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_CVAR_UPDATE");
        const handle = self.peekInt(call, args[1]) - 1; // written back by REGISTER
        if (handle < 0 or handle >= self.ncvars) return 0;
        self.cvars[@intCast(handle)].modcount += 1;
        self.writeVmCvar(call, args[1], @intCast(handle));
        return 0;
    }

    fn hCvarSet(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_CVAR_SET");
        const name = self.str(call, args[1]);
        const value = self.str(call, args[2]);
        self.rec.line("    set: {s} = \"{s}\"", .{ name, value });
        if (self.findCvar(name)) |idx| setCvarValue(&self.cvars[idx], value);
        return 0;
    }

    fn hCvarIntValue(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_CVAR_VARIABLE_INTEGER_VALUE");
        const name = self.str(call, args[1]);
        self.rec.line("    readint: {s}", .{name});
        if (self.cvar_glob_watch.len != 0 and (std.mem.eql(u8, self.cvar_glob_watch, "*") or std.mem.eql(u8, name, self.cvar_glob_watch))) {
            if (read_pc_hook) |pc| std.debug.print("CVARACC readint {s} pc={x}\n", .{ name, pc() });
        }
        if (self.findCvar(name)) |idx| return self.cvars[idx].integer;
        return 0;
    }

    fn hCvarStringBuffer(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_CVAR_VARIABLE_STRING_BUFFER");
        const name = self.str(call, args[1]);
        self.rec.line("    readstr: {s}", .{name});
        if (self.findCvar(name)) |idx| {
            self.copyOut(call, args[2], args[3], self.cvars[idx].vstr[0..self.cvars[idx].slen]);
        } else {
            self.copyOut(call, args[2], args[3], "");
        }
        return 0;
    }

    fn hTrace(self: *Engine, args: [*]const isize) isize {
        if (self.scan_trace_pc != 0xFFFF_FFFF) {
            if (read_pc_hook) |pc| {
                if (pc() == self.scan_trace_pc) self.scanAngles();
            }
        }
        const call = trapNum("G_TRACE");
        if (self.dump_pmove) {
            self.dump_trace_n += 1;
            // Reverse-engineering aid: dump the live pmove_t/playerState_t
            // around a chosen trace window so struct offsets can be pinned
            // by value.  QVMREC_DUMP=1 turns it on; the window defaults to
            // the first 25 traces and is overridable with
            // QVMREC_DUMP_FROM / QVMREC_DUMP_TO.
            if (self.dump_trace_n >= self.dump_from and self.dump_trace_n <= self.dump_to) {
                // Which bytecode site issued this trace.  The pc alone was
                // ambiguous across two nearby call sites in PM_StepUp; with
                // it printed next to the args there is no guessing which
                // trace in the log a given dump belongs to.  Read through a
                // hook rather than importing interp: qvmdiff links this shim
                // without the interpreter, and interp's externs (vm_debugLevel
                // et al) have no provider on that side.
                if (read_pc_hook) |pc| {
                    self.rec.line("    issuing pc = {x}", .{pc()});
                }
                self.dumpPmoveStruct();
            }
            if (self.dump_trace_n > self.dump_to) self.dump_pmove = false;
        }
        const start = self.peekVec3(call, args[2]);
        const mins = self.peekVec3(call, args[3]);
        const maxs = self.peekVec3(call, args[4]);
        const end = self.peekVec3(call, args[5]);
        var res = pmove.TraceResult{ .fraction = 1.0, .endpos = end };
        worldtrace.traceFn(&res, start, mins, maxs, end, @truncate(args[6]), @truncate(args[7]));
        // write the 56-byte trace_t (q_shared.h:867)
        const base = vmargs.block(self.vm, call, args[1], 56) orelse return 0;
        const b: [*]align(4) u8 = @ptrCast(@alignCast(base));
        const fr = @as(*align(4) f32, @ptrCast(b + 8));
        fr.* = res.fraction;
        @as(*align(4) i32, @ptrCast(b + 0)).* = @intFromBool(res.allsolid);
        @as(*align(4) i32, @ptrCast(b + 4)).* = @intFromBool(res.start_solid);
        const ep: *align(4) [3]f32 = @ptrCast(b + 12);
        ep.* = res.endpos;
        const pn: *align(4) [3]f32 = @ptrCast(b + 24);
        pn.* = res.plane_normal;
        @as(*align(4) f32, @ptrCast(b + 36)).* = dotPlaneDist(res.endpos, res.plane_normal);
        b[40] = planeType(res.plane_normal);
        b[41] = signbits(res.plane_normal);
        @as(*align(4) i32, @ptrCast(b + 44)).* = res.surface_flags;
        @as(*align(4) i32, @ptrCast(b + 48)).* = 0; // contents: not carried in TraceResult
        @as(*align(4) i32, @ptrCast(b + 52)).* = res.entity;
        // Decode the trace inputs and the result the engine handed back.
        // Both the QVM oracle and the native module run through this same
        // handler, so these lines are directly comparable -- without them
        // the value diff sees a bare G_TRACE with no movement data at all.
        self.rec.line("    trace ({d:.5},{d:.5},{d:.5})->({d:.5},{d:.5},{d:.5}) mins=({d:.1},{d:.1},{d:.1}) maxs=({d:.1},{d:.1},{d:.1}) mask={d} clip={d} | f={d:.6} end=({d:.5},{d:.5},{d:.5}) norm=({d:.5},{d:.5},{d:.5}) ent={d} allsolid={d} start={d}", .{
            start[0],                     start[1],                     start[2],
            end[0],                       end[1],                       end[2],
            mins[0],                      mins[1],                      mins[2],
            maxs[0],                      maxs[1],                      maxs[2],
            @as(i32, @truncate(args[6])), @as(i32, @truncate(args[7])), res.fraction,
            res.endpos[0],                res.endpos[1],                res.endpos[2],
            res.plane_normal[0],          res.plane_normal[1],          res.plane_normal[2],
            res.entity,                   @intFromBool(res.allsolid),   @intFromBool(res.start_solid),
        });
        return 0;
    }

    fn hPointContents(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_POINT_CONTENTS");
        const p = self.peekVec3(call, args[1]);
        return worldtrace.pointContentsFn(p, @truncate(args[2]));
    }

    fn hLinkEntity(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_LINKENTITY");
        self.links += 1;
        // entityState_t.number is the first int of the sharedEntity
        const num = self.peekInt(call, args[1]);
        self.rec.line("    link ent {d}", .{num});
        if (self.link_es != 0 and num >= self.link_es_lo and num <= self.link_es_hi) {
            // QVMREC_LINKES: hexdump the linked entityState (ints and float
            // readings) so the native port can replicate corpse/item states.
            const base: usize = @intCast(args[1]);
            var w: usize = 0;
            while (w < self.link_es_words) : (w += 1) {
                const v = self.peekInt(call, @intCast(base + w * 4));
                const u: u32 = @bitCast(@as(i32, @truncate(v)));
                const fv: f32 = @bitCast(u);
                std.debug.print("ES{d}+{d:>2} 0x{x:0>8} {d:.4}\n", .{ num, w * 4, u, fv });
            }
        }
        if (self.link_pc) {
            if (read_pc_hook) |pc| {
                std.debug.print("LINK ent {d} from pc = {x}\n", .{ num, pc() });
            }
        }
        if (link_notify) |f| f(num, true);
        return 0;
    }

    fn hUnlinkEntity(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_UNLINKENTITY");
        self.unlinks += 1;
        const num = self.peekInt(call, args[1]);
        self.rec.line("    unlink ent {d}", .{num});
        if (link_notify) |f| f(num, false);
        return 0;
    }

    fn hSnapVector(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_SNAPVECTOR");
        const v = self.peekVec3(call, args[1]);
        var out: [3]f32 = undefined;
        for (v, 0..) |c, i| {
            // BG_SnapVector: truncate toward negative infinity to 1/4 unit
            var j: i32 = @intFromFloat(@floor(c * 4.0));
            if (@as(f32, @floatFromInt(j)) > c * 4.0) j -= 1;
            out[i] = @as(f32, @floatFromInt(j)) / 4.0;
        }
        const p: [*]align(4) f32 = @ptrCast(@alignCast(vmargs.block(self.vm, call, args[1], 12) orelse return 0));
        p[0] = out[0];
        p[1] = out[1];
        p[2] = out[2];
        return 0;
    }

    fn hGetUsercmd(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_GET_USERCMD");
        const cn: usize = @intCast(@max(args[1], 0));
        if (cn >= MAX_CLIENTS) return 0;
        const cmd = self.usercmds[cn];
        const base = vmargs.block(self.vm, call, args[2], 24) orelse return 0;
        const b: [*]align(4) u8 = @ptrCast(@alignCast(base));
        @as(*align(4) i32, @ptrCast(b + 0)).* = cmd.serverTime;
        @as(*align(4) [3]i32, @ptrCast(b + 4)).* = cmd.angles;
        @as(*align(4) i32, @ptrCast(b + 16)).* = cmd.buttons;
        b[20] = cmd.weapon;
        b[21] = @bitCast(cmd.forwardmove);
        b[22] = @bitCast(cmd.rightmove);
        b[23] = @bitCast(cmd.upmove);
        return 1;
    }

    fn hSendServerCommand(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_SEND_SERVER_COMMAND");
        const cn: i32 = @truncate(args[1]);
        const s = self.str(call, args[2]);
        var flat: [2048]u8 = undefined;
        self.rec.line("    srvcmd[{d}]: {s}", .{ cn, oneLine(&flat, s) });
        return 0;
    }

    fn hSetConfigstring(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_SET_CONFIGSTRING");
        const num: usize = @intCast(@max(args[1], 0));
        if (num >= MAX_CONFIGSTRINGS) return 0;
        const s = self.str(call, args[2]);
        if (self.cs_pc_watch >= 0 and num == @as(usize, @intCast(self.cs_pc_watch))) {
            if (read_pc_hook) |pc| {
                std.debug.print("CSPC cs[{d}] <- \"{s}\" pc={x} buf={x}\n", .{ num, s, pc(), @as(u32, @bitCast(@as(i32, @truncate(args[2])))) });
            }
        }
        self.setConfigstring(num, s);
        self.rec.line("    cs[{d}] = \"{s}\"", .{ num, s });
        return 0;
    }

    fn hGetConfigstring(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_GET_CONFIGSTRING");
        const num: usize = @intCast(@max(args[1], 0));
        if (num >= MAX_CONFIGSTRINGS) return 0;
        self.copyOut(call, args[2], args[3], self.cs[num][0..self.cs_len[num]]);
        return 0;
    }

    fn hGetUserinfo(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_GET_USERINFO");
        const cn: usize = @intCast(@max(args[1], 0));
        if (cn >= MAX_CLIENTS) return 0;
        self.copyOut(call, args[2], args[3], self.userinfo[cn][0..self.ui_len[cn]]);
        return 0;
    }

    fn hSetUserinfo(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_SET_USERINFO");
        const cn: usize = @intCast(@max(args[1], 0));
        if (cn >= MAX_CLIENTS) return 0;
        const s = self.str(call, args[2]);
        const n = @min(s.len, MAX_INFO_STRING - 1);
        @memcpy(self.userinfo[cn][0..n], s[0..n]);
        self.userinfo[cn][n] = 0;
        self.ui_len[cn] = n;
        return 0;
    }

    fn hGetServerinfo(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_GET_SERVERINFO");
        self.copyOut(call, args[1], args[2], self.serverinfo[0..self.si_len]);
        return 0;
    }

    // -- filesystem -------------------------------------------------------

    /// G_FS_FOPEN_FILE( const char *qpath, fileHandle_t *file, fsMode_t mode )
    fn hFsOpen(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_FS_FOPEN_FILE");
        const qpath = self.str(call, args[1]);
        self.rec.line("    fopen: {s}", .{qpath});
        const mode: i32 = @truncate(args[3]);
        const io = self.io orelse return -1;
        // Resolve qpath under fs_root.  Read-only modes open existing files;
        // write modes create them.
        const full = std.fs.path.join(self.scratch(), &.{ self.fs_root, qpath }) catch return -1;
        const file: std.Io.File = if (mode == 1 or mode == 3) blk: {
            // FS_WRITE / FS_APPEND: create/truncate.
            break :blk std.Io.Dir.cwd().createFile(io, full, .{}) catch return -1;
        } else blk: {
            // FS_READ: open existing.  The real engine's filesystem is
            // case-insensitive; the extracted tree keeps the pk3's mixed
            // case (e.g. lower_3.MD3), so fall back to a case-insensitive
            // match in the parent directory before giving up.
            if (std.Io.Dir.cwd().openFile(io, full, .{})) |f| {
                break :blk f;
            } else |_| {
                const ci = self.resolveCaseInsensitive(io, full) orelse {
                    self.pokeInt(call, args[2], 0);
                    return -1;
                };
                break :blk std.Io.Dir.cwd().openFile(io, ci, .{}) catch {
                    self.pokeInt(call, args[2], 0);
                    return -1;
                };
            }
        };
        // Allocate a slot (1-based handle).
        const slot = for (&self.files, 1..) |*fs, i| {
            if (fs.f == null) break i;
        } else return -1;
        self.files[slot - 1].f = file;
        self.pokeInt(call, args[2], @intCast(slot));
        // trap_FS_FOpenFile returns the file length for read modes (the
        // game uses it to size its read buffer); 0 for write modes.
        const ret: isize = if (mode == 0) blk: {
            const st = file.stat(io) catch break :blk 0;
            break :blk @intCast(st.size);
        } else 0;
        return ret;
    }

    /// G_FS_READ( void *buffer, int len, fileHandle_t f )
    fn hFsRead(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_FS_READ");
        const len: usize = @intCast(@max(args[2], 0));
        const handle: usize = @intCast(args[3]);
        if (handle == 0 or handle > self.files.len) return -1;
        const file = self.files[handle - 1].f orelse return -1;
        const io = self.io orelse return -1;
        const buf = vmargs.block(self.vm, call, args[1], @intCast(len)) orelse return -1;
        const b: [*]u8 = @ptrCast(buf);
        const n = file.readPositionalAll(io, b[0..len], self.files[handle - 1].pos) catch 0;
        self.files[handle - 1].pos += n;
        return @intCast(n);
    }

    /// G_FS_WRITE( const void *buffer, int len, fileHandle_t f )
    fn hFsWrite(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_FS_WRITE");
        const len: usize = @intCast(@max(args[2], 0));
        const handle: usize = @intCast(args[3]);
        if (handle == 0 or handle > self.files.len) return -1;
        const file = self.files[handle - 1].f orelse return -1;
        const io = self.io orelse return -1;
        const buf = vmargs.block(self.vm, call, args[1], @intCast(len)) orelse return -1;
        const b: [*]const u8 = @ptrCast(buf);
        file.writeStreamingAll(io, b[0..len]) catch return -1;
        return @intCast(len);
    }

    /// G_FS_FCLOSE_FILE( fileHandle_t f )
    fn hFsClose(self: *Engine, args: [*]const isize) isize {
        const handle: usize = @intCast(args[1]);
        if (handle == 0 or handle > self.files.len) return 0;
        if (self.files[handle - 1].f) |file| {
            if (self.io) |io| file.close(io);
        }
        self.files[handle - 1] = .{};
        return 0;
    }

    /// G_FS_SEEK( fileHandle_t f, int offset, int whence ) -> new pos
    fn hFsSeek(self: *Engine, args: [*]const isize) isize {
        const handle: usize = @intCast(args[1]);
        const offset: i64 = @intCast(args[2]);
        const whence: i32 = @truncate(args[3]);
        if (handle == 0 or handle > self.files.len) return -1;
        const f = &self.files[handle - 1];
        const file = f.f orelse return -1;
        const io = self.io orelse return -1;
        const newpos: i64 = switch (whence) {
            0 => offset, // FS_SEEK_SET
            1 => @as(i64, @intCast(f.pos)) + offset, // FS_SEEK_CUR
            2 => blk: { // FS_SEEK_END: need the real file size
                const st = file.stat(io) catch return -1;
                break :blk @as(i64, @intCast(st.size)) + offset;
            },
            else => return -1,
        };
        if (newpos < 0) return -1;
        f.pos = @intCast(newpos);
        return @intCast(newpos);
    }

    /// G_GET_ENTITY_TOKEN( char *buffer, int bufferSize ) -> qboolean
    fn hGetEntityToken(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_GET_ENTITY_TOKEN");
        if (self.entity_index >= self.entity_tokens.len) return 0;
        const tok = self.entity_tokens[self.entity_index];
        self.entity_index += 1;
        self.copyOut(call, args[1], args[2], tok);
        self.rec.line("    tok[{d}]: {s}", .{ self.entity_index - 1, tok });
        return 1;
    }

    /// Find `path` ignoring case in its parent directory, returning the
    /// real on-disk path, or null if no match.  Mirrors the engine's
    /// case-insensitive FS lookup.
    fn resolveCaseInsensitive(self: *Engine, io: std.Io, path: []const u8) ?[]const u8 {
        const dir = std.fs.path.dirname(path) orelse return null;
        const base = std.fs.path.basename(path);
        const alloc = self.scratch();
        const d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch return null) |entry| {
            if (entry.kind != .file) continue;
            if (std.ascii.eqlIgnoreCase(entry.name, base)) {
                return std.fs.path.join(alloc, &.{ dir, entry.name }) catch null;
            }
        }
        return null;
    }

    fn scratch(self: *Engine) std.mem.Allocator {
        // A tiny fixed buffer for path joins; reused per call (single-threaded).
        const S = struct {
            var buf: [4096]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = undefined;
        };
        if (S.fba.end_index > S.buf.len) S.fba = std.heap.FixedBufferAllocator.init(&S.buf);
        _ = self;
        return S.fba.allocator();
    }

    fn hError(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("G_ERROR");
        const s = self.str(call, args[1]);
        self.error_flag = true;
        self.error_len = @min(s.len, self.error_text.len);
        @memcpy(self.error_text[0..self.error_len], s[0..self.error_len]);
        // trap_Error is fatal: the real engine longjmps out of the VM via
        // Com_Error(ERR_DROP).  The recorder's qvmrec_catch frame catches
        // it and records the scenario as errored.
        t.Com_Error(t.ERR_DROP, "%s", s.ptr);
    }

    // -- dispatch -----------------------------------------------------------

    // ---- idTech3 shared VM traps (qcommon.h sharedTraps_t, 100-114) ----
    // These are not UrT-specific: every module (cgame/ui/qagame) routes
    // libc-style memory ops and the transcendental/vector math the QVM can't
    // do natively through them.  The game passes floats as their raw 32-bit
    // pattern in the arg slot, so the float traps bitcast rather than
    // numeric-convert.

    fn farg(v: isize) f32 {
        return @bitCast(@as(i32, @truncate(v)));
    }

    fn fret(f: f32) isize {
        const bits: i32 = @bitCast(f);
        return @as(isize, bits);
    }

    // TRAP_MEMSET(dest, fill, size)
    fn hMemset(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("TRAP_MEMSET");
        const size: usize = @intCast(@max(args[3], 0));
        if (size == 0) return 0;
        const dst: [*]u8 = @ptrCast(vmargs.block(self.vm, call, args[1], @intCast(size)) orelse return 0);
        @memset(dst[0..size], @intCast(@as(u8, @bitCast(@as(i8, @intCast(args[2] & 0xff))))));
        return 0;
    }

    // TRAP_MEMCPY(dest, src, len) — the game builds its contiguous
    // spawn-var string pool with this: each key/value token is copied from
    // the G_GET_ENTITY_TOKEN buffer into the pool, dest advancing by the
    // previous len (NUL included).  Without a real copy the pool stays
    // empty and SP_worldspawn's G_SpawnString("classname") returns the
    // default, tripping the worldspawn check.
    fn hMemcpy(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("TRAP_MEMCPY");
        const len: usize = @intCast(@max(args[3], 0));
        if (len == 0) return 0;
        const src: [*]const u8 = @ptrCast(vmargs.block(self.vm, call, args[2], @intCast(len)) orelse return 0);
        const dst: [*]u8 = @ptrCast(vmargs.block(self.vm, call, args[1], @intCast(len)) orelse return 0);
        @memcpy(dst[0..len], src[0..len]);
        return 0;
    }

    // TRAP_STRNCPY(dest, src, n) — copies at most n bytes, NUL-terminating.
    fn hStrncpy(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("TRAP_STRNCPY");
        const n: usize = @intCast(@max(args[3], 0));
        if (n == 0) return 0;
        const src: [*]const u8 = @ptrCast(vmargs.block(self.vm, call, args[2], @intCast(n)) orelse return 0);
        const dst: [*]u8 = @ptrCast(vmargs.block(self.vm, call, args[1], @intCast(n)) orelse return 0);
        const slen = @min(std.mem.indexOfScalar(u8, src[0..n], 0) orelse n, n);
        @memcpy(dst[0..slen], src[0..slen]);
        // strncpy pads the remainder with NULs.
        if (slen < n) @memset(dst[slen..n], 0);
        return 0;
    }

    fn hSin(_: *Engine, args: [*]const isize) isize {
        return fret(@sin(farg(args[1])));
    }
    fn hCos(_: *Engine, args: [*]const isize) isize {
        return fret(@cos(farg(args[1])));
    }
    fn hAtan2(_: *Engine, args: [*]const isize) isize {
        return fret(std.math.atan2(farg(args[1]), farg(args[2])));
    }
    fn hSqrt(self: *Engine, args: [*]const isize) isize {
        if (self.dump_vsqrt) {
            const mask: usize = @intCast(self.vm.dataMask);
            const img: [*]align(1) i32 = @ptrCast(self.vm.dataBase.?);
            const X = img[(0x2166ca0 & mask) / 4];
            const Y = img[(@as(usize, @as(u32, @bitCast(X))) & mask) / 4];
            const vx: f32 = @bitCast(img[(@as(usize, @as(u32, @bitCast(Y + 32))) & mask) / 4]);
            const vy: f32 = @bitCast(img[(@as(usize, @as(u32, @bitCast(Y + 36))) & mask) / 4]);
            const vz: f32 = @bitCast(img[(@as(usize, @as(u32, @bitCast(Y + 40))) & mask) / 4]);
            const gg: fn (*Engine, usize) f32 = struct {
                fn f(e: *Engine, a: usize) f32 {
                    const m: usize = @intCast(e.vm.dataMask);
                    const im: [*]align(1) i32 = @ptrCast(e.vm.dataBase.?);
                    return @bitCast(im[(a & m) / 4]);
                }
            }.f;
            self.rec.line("    vsqrt arg={d:.6} vel=({d:.6},{d:.6},{d:.6}) g52ac={d:.4} g52b0={d:.4} g52c0={d:.4} g52c4={d:.4} g52d8={d:.4}", .{ farg(args[1]), vx, vy, vz, gg(self, 0x52ac), gg(self, 0x52b0), gg(self, 0x52c0), gg(self, 0x52c4), gg(self, 0x52d8) });
        }
        return fret(@sqrt(@max(farg(args[1]), 0)));
    }
    fn hFloor(_: *Engine, args: [*]const isize) isize {
        return fret(@floor(farg(args[1])));
    }
    fn hCeil(_: *Engine, args: [*]const isize) isize {
        return fret(@ceil(farg(args[1])));
    }

    // TRAP_ANGLEVECTORS(angles, forward, right, up) — angles[3] -> three
    // unit vectors (any of the outputs may be NULL).
    fn hAngleVectors(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("TRAP_ANGLEVECTORS");
        const ang = self.peekVec3(call, args[1]);
        var fwd: pmove.Vec3 = .{ 0, 0, 0 };
        var right: pmove.Vec3 = .{ 0, 0, 0 };
        var up: pmove.Vec3 = .{ 0, 0, 0 };
        pmove.angleVectors(ang, &fwd, &right, &up);
        if (args[2] != 0) self.writeVec3(call, args[2], fwd);
        if (args[3] != 0) self.writeVec3(call, args[3], right);
        if (args[4] != 0) self.writeVec3(call, args[4], up);
        return 0;
    }

    // TRAP_PERPENDICULARVECTOR(out, in) — out = a unit vector perpendicular
    // to in (idTech3: pick the smallest axis to avoid degeneracy).
    fn hPerpendicularVector(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("TRAP_PERPENDICULARVECTOR");
        const v = self.peekVec3(call, args[2]);
        var out: [3]f32 = undefined;
        const ax = @abs(v[0]);
        const ay = @abs(v[1]);
        const az = @abs(v[2]);
        if (ax >= ay and ax >= az) {
            // x is largest -> perpendicular in the y/z plane
            const inv = 1.0 / @sqrt(v[1] * v[1] + v[2] * v[2]);
            out = .{ 0, v[2] * inv, -v[1] * inv };
        } else if (ay >= az) {
            const inv = 1.0 / @sqrt(v[0] * v[0] + v[2] * v[2]);
            out = .{ -v[2] * inv, 0, v[0] * inv };
        } else {
            const inv = 1.0 / @sqrt(v[0] * v[0] + v[1] * v[1]);
            out = .{ v[1] * inv, -v[0] * inv, 0 };
        }
        self.writeVec3(call, args[1], out);
        return 0;
    }

    // TRAP_MATRIXMULTIPLY(a, b, out) — 3x3 row-major product (matrix3).
    fn hMatrixMultiply(self: *Engine, args: [*]const isize) isize {
        const call = trapNum("TRAP_MATRIXMULTIPLY");
        const a = self.peekMat(call, args[1]);
        const b = self.peekMat(call, args[2]);
        var out: [9]f32 = undefined;
        for (0..3) |i| for (0..3) |j| {
            out[i * 3 + j] = a[i * 3 + 0] * b[0 * 3 + j] +
                a[i * 3 + 1] * b[1 * 3 + j] +
                a[i * 3 + 2] * b[2 * 3 + j];
        };
        self.writeMat(call, args[3], out);
        return 0;
    }

    fn peekMat(self: *Engine, call: i32, addr: isize) [9]f32 {
        const blk = vmargs.block(self.vm, call, addr, 36) orelse return zero_mat;
        const p: [*]const f32 = @ptrCast(@alignCast(blk));
        return .{ p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7], p[8] };
    }

    fn writeMat(self: *Engine, call: i32, addr: isize, m: [9]f32) void {
        if (addr == 0) return;
        const blk = vmargs.block(self.vm, call, addr, 36) orelse return;
        const p: *align(4) [9]f32 = @ptrCast(@alignCast(blk));
        p.* = m;
    }

    fn writeVec3(self: *Engine, call: i32, addr: isize, v: [3]f32) void {
        if (addr == 0) return;
        const blk = vmargs.block(self.vm, call, addr, 12) orelse return;
        const p: *align(4) [3]f32 = @ptrCast(@alignCast(blk));
        p.* = v;
    }

    pub fn dispatch(self: *Engine, args: [*]const isize) isize {
        const num: i32 = @intCast(args[0]);
        const name = trap_names.name(num);
        self.rec.line("{d} {s} {d} {d} {d} {d} {d}", .{ self.rec.seq, name, args[1], args[2], args[3], args[4], args[5] });

        if (num == trapNum("G_PRINT")) {
            var pflat: [2048]u8 = undefined;
            self.rec.line("    print: \"{s}\"", .{oneLine(&pflat, self.str(num, args[1]))});
            // QVMREC_TEAMSCAN=1: when G_InitGame's "%i teams with %i
            // entities" line prints (fmt string at data offset 36449),
            // replay func2344's scan over g_entities so the counted
            // entities and their team strings (gentity_t+612) are visible.
            if (self.team_scan and args[2] == 36449) self.dumpTeamScan(num);
            return 0;
        } else if (num == trapNum("G_ERROR")) return self.hError(args) else if (num == trapNum("G_MILLISECONDS")) {
            if (clock_sink) |f| f(self.clock_ms);
            return @intCast(self.clock_ms);
        } else if (num == trapNum("G_CVAR_REGISTER")) return self.hCvarRegister(args) else if (num == trapNum("G_CVAR_UPDATE")) return self.hCvarUpdate(args) else if (num == trapNum("G_CVAR_SET")) return self.hCvarSet(args) else if (num == trapNum("G_CVAR_VARIABLE_INTEGER_VALUE")) return self.hCvarIntValue(args) else if (num == trapNum("G_CVAR_VARIABLE_STRING_BUFFER")) return self.hCvarStringBuffer(args) else if (num == trapNum("G_ARGC")) return @intCast(self.argc) else if (num == trapNum("G_ARGV")) {
            const n: usize = @intCast(@max(args[1], 0));
            const src: []const u8 = if (n < self.argc) std.mem.sliceTo(&self.argv[n], 0) else "";
            self.copyOut(num, args[2], args[3], src);
            return 0;
        } else if (num == trapNum("G_SEND_CONSOLE_COMMAND")) return 0 else if (num == trapNum("G_LOCATE_GAME_DATA")) return 0 else if (num == trapNum("G_DROP_CLIENT")) return 0 else if (num == trapNum("G_SEND_SERVER_COMMAND")) return self.hSendServerCommand(args) else if (num == trapNum("G_SET_CONFIGSTRING")) return self.hSetConfigstring(args) else if (num == trapNum("G_GET_CONFIGSTRING")) return self.hGetConfigstring(args) else if (num == trapNum("G_GET_USERINFO")) return self.hGetUserinfo(args) else if (num == trapNum("G_SET_USERINFO")) return self.hSetUserinfo(args) else if (num == trapNum("G_GET_SERVERINFO")) return self.hGetServerinfo(args) else if (num == trapNum("G_TRACE") or num == trapNum("G_TRACECAPSULE")) return self.hTrace(args) else if (num == trapNum("G_POINT_CONTENTS")) return self.hPointContents(args) else if (num == trapNum("G_LINKENTITY")) return self.hLinkEntity(args) else if (num == trapNum("G_UNLINKENTITY")) return self.hUnlinkEntity(args) else if (num == trapNum("G_SNAPVECTOR")) return self.hSnapVector(args) else if (num == trapNum("G_GET_USERCMD")) return self.hGetUsercmd(args) else if (num == trapNum("G_FS_FOPEN_FILE")) return self.hFsOpen(args) else if (num == trapNum("G_FS_READ")) return self.hFsRead(args) else if (num == trapNum("G_FS_WRITE")) return self.hFsWrite(args) else if (num == trapNum("G_FS_FCLOSE_FILE")) return self.hFsClose(args) else if (num == trapNum("G_FS_SEEK")) return self.hFsSeek(args) else if (num == trapNum("G_GET_ENTITY_TOKEN")) return self.hGetEntityToken(args) else if (num == trapNum("TRAP_MEMSET")) return self.hMemset(args) else if (num == trapNum("TRAP_MEMCPY")) return self.hMemcpy(args) else if (num == trapNum("TRAP_STRNCPY")) return self.hStrncpy(args) else if (num == trapNum("TRAP_SIN")) return self.hSin(args) else if (num == trapNum("TRAP_COS")) return self.hCos(args) else if (num == trapNum("TRAP_ATAN2")) return self.hAtan2(args) else if (num == trapNum("TRAP_SQRT")) return self.hSqrt(args) else if (num == trapNum("TRAP_FLOOR")) return self.hFloor(args) else if (num == trapNum("TRAP_CEIL")) return self.hCeil(args) else if (num == trapNum("TRAP_ANGLEVECTORS")) return self.hAngleVectors(args) else if (num == trapNum("TRAP_PERPENDICULARVECTOR")) return self.hPerpendicularVector(args) else if (num == trapNum("TRAP_MATRIXMULTIPLY")) return self.hMatrixMultiply(args) else if (num >= 200) return 0; // botlib + extensions: logged, stubbed
        return 0;
    }
};

fn dotPlaneDist(p: [3]f32, n: [3]f32) f32 {
    return p[0] * n[0] + p[1] * n[1] + p[2] * n[2];
}

fn planeType(n: [3]f32) u8 {
    if (@abs(n[0]) > 0.9) return 0; // PLANE_X
    if (@abs(n[1]) > 0.9) return 1; // PLANE_Y
    if (@abs(n[2]) > 0.9) return 2; // PLANE_Z
    return 3; // PLANE_NON_AXIAL
}

fn signbits(n: [3]f32) u8 {
    var s: u8 = 0;
    if (n[0] < 0) s |= 1;
    if (n[1] < 0) s |= 2;
    if (n[2] < 0) s |= 4;
    return s;
}

/// Process-global engine pointer so the C-ABI syscall can reach it (the VM
/// calls traps reentrantly; one shim instance per process is by design).
var g_engine: ?*Engine = null;

pub fn engineSyscall(args: [*]const isize) callconv(.c) isize {
    const e = g_engine orelse return 0;
    return e.dispatch(args);
}

/// Variadic dispatcher handed to a native module's `dllEntry` — the C-ABI
/// twin of `engineSyscall`.  The real engine's `VM_DllSyscall(int num, ...)`
/// packs the varargs into the QVM arg buffer; here we collect them into a
/// stack array and feed the same `dispatch`.  Traps use at most 8 args
/// (G_TRACE), so we read that many; unused slots stay zero and the
/// per-trap handler only touches the ones it needs.
pub fn dllSyscall(num: isize, ...) callconv(.c) isize {
    var args: [16]isize = undefined;
    @memset(&args, 0);
    args[0] = num;
    var va = @cVaStart();
    defer @cVaEnd(&va);
    var i: usize = 1;
    while (i < 16) : (i += 1) {
        args[i] = @cVaArg(&va, isize);
    }
    const e = g_engine orelse return 0;
    return e.dispatch(&args);
}

pub fn attach(e: *Engine) void {
    g_engine = e;
}

/// Tokenize a Q3 BSP's LUMP_ENTITIES (lump 0) the way COM_Parse does:
/// whitespace-separated tokens with quoted strings unquoted and braces as
/// standalone tokens.  The lump is a NUL-terminated C string, so we trim
/// at the first NUL rather than emitting it as a trailing token.  Both the
/// recorder (QVM oracle) and the differential (native module) load the
/// map's entity tokens through here so trap_GetEntityToken streams the same
/// spawn text to either side.
pub fn loadEntityTokens(io: std.Io, gpa: std.mem.Allocator, bsp_path: []const u8) ![]const []const u8 {
    const bsp = try std.Io.Dir.cwd().readFileAlloc(io, bsp_path, gpa, .limited(1 << 24));
    const off = std.mem.readInt(i32, bsp[8..12], .little);
    const len = std.mem.readInt(i32, bsp[12..16], .little);
    var text = bsp[@intCast(off)..@intCast(off + len)];
    if (std.mem.indexOfScalar(u8, text, 0)) |z| text = text[0..z];

    var list = std.ArrayList([]const u8).empty;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
        if (i >= text.len) break;
        const start = i;
        if (text[i] == '"') {
            i += 1;
            const qstart = i;
            while (i < text.len and text[i] != '"') i += 1;
            const qend = i;
            if (i < text.len) i += 1;
            try list.append(gpa, text[qstart..qend]);
            continue;
        } else if (text[i] == '{' or text[i] == '}') {
            i += 1;
        } else {
            while (i < text.len and !std.ascii.isWhitespace(text[i]) and text[i] != '{' and text[i] != '}') i += 1;
        }
        try list.append(gpa, text[start..i]);
    }
    return list.toOwnedSlice(gpa);
}

// Com_Error is provided by the host: the C stubs in tools/qvmrec/stubs.c
// (longjmp to the scenario catch frame) for the recorder, and the same
// file for the shim's unit tests.  The shim calls it through the extern
// t.Com_Error declared in vm/types.zig; it never defines it itself, so
// the recorder and the shim share one definition.

// ---------------------------------------------------------------------------
// Tests — synthetic VM data segment, no real QVM required.
// ---------------------------------------------------------------------------

const testing = std.testing;

const FakeVm = struct {
    vm: Vm = std.mem.zeroes(Vm),
    raw: []u8 = undefined,
    data: []align(4) u8 = undefined,

    fn init(self: *FakeVm) !void {
        self.raw = try testing.allocator.alloc(u8, 16384);
        self.data = @alignCast(self.raw);
        errdefer testing.allocator.free(self.raw);
        @memset(self.data, 0);
        self.vm.dataBase = @ptrCast(self.data.ptr);
        self.vm.dataMask = @intCast(self.data.len - 1);
        self.vm.entryPoint = null;
    }

    fn addr(_: *FakeVm, off: usize) isize {
        return @intCast(off);
    }

    fn writeStr(self: *FakeVm, off: usize, s: []const u8) void {
        @memcpy(self.data[off .. off + s.len], s);
        self.data[off + s.len] = 0;
    }

    fn writeF32x3(self: *FakeVm, off: usize, v: [3]f32) void {
        const p: *align(4) [3]f32 = @ptrCast(@alignCast(self.data[off..]));
        p.* = v;
    }

    fn readI32(self: *FakeVm, off: usize) i32 {
        return @as(*align(4) const i32, @ptrCast(@alignCast(&self.data[off]))).*;
    }

    fn readF32(self: *FakeVm, off: usize) f32 {
        return @as(*align(4) const f32, @ptrCast(@alignCast(&self.data[off]))).*;
    }
};

test "cvar register + update roundtrip through the VM segment" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);

    const rec_buf = try testing.allocator.alloc(u8, 65536);
    defer testing.allocator.free(rec_buf);
    var rec = Recorder{ .buf = rec_buf };

    var eng = Engine{};
    eng.vm = &fake.vm;
    eng.rec = &rec;
    attach(&eng);

    // VM-side strings: name at 3800, default at 3810, vmCvar at 3900
    fake.writeStr(3800, "g_speed");
    fake.writeStr(3810, "320");
    const args = [_]isize{ trapNum("G_CVAR_REGISTER"), fake.addr(3900), fake.addr(3800), fake.addr(3810), 1 };
    _ = eng.dispatch(&args);

    try testing.expectEqual(@as(usize, 1), eng.ncvars);
    try testing.expectEqualStrings("g_speed", eng.cvars[0].name[0..eng.cvars[0].nlen]);
    try testing.expectEqual(@as(f32, 320), fake.readF32(3908)); // value at +8
    try testing.expectEqual(@as(i32, 320), fake.readI32(3912)); // integer at +12
    try testing.expectEqual(@as(i32, 1), fake.readI32(3900)); // handle = idx+1

    // set changes the store; update writes it back
    fake.writeStr(3820, "500");
    const setargs = [_]isize{ trapNum("G_CVAR_SET"), fake.addr(3800), fake.addr(3820), 0, 0, 0 };
    _ = eng.dispatch(&setargs);
    const upargs = [_]isize{ trapNum("G_CVAR_UPDATE"), fake.addr(3900), 0, 0, 0, 0 };
    _ = eng.dispatch(&upargs);
    try testing.expectEqual(@as(f32, 500), fake.readF32(3908));
    try testing.expectEqual(@as(i32, 1), fake.readI32(3904)); // modcount incremented
}

test "configstring set/get" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);
    var rec = Recorder{ .buf = try testing.allocator.alloc(u8, 65536) };
    defer testing.allocator.free(rec.buf);
    var eng = Engine{ .vm = &fake.vm, .rec = &rec };

    fake.writeStr(100, "\\map\\ut4_firingrange");
    _ = eng.dispatch(&[_]isize{ trapNum("G_SET_CONFIGSTRING"), 2, fake.addr(100), 0, 0, 0 });
    _ = eng.dispatch(&[_]isize{ trapNum("G_GET_CONFIGSTRING"), 2, fake.addr(200), 64, 0, 0 });
    try testing.expectEqualStrings("\\map\\ut4_firingrange", fake.data[200..220]);
}

test "argv serves the scripted command line" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);
    var rec = Recorder{ .buf = try testing.allocator.alloc(u8, 65536) };
    defer testing.allocator.free(rec.buf);
    var eng = Engine{ .vm = &fake.vm, .rec = &rec };
    eng.setArgv(&.{ "give", "ut_weapon_lr" });

    try testing.expectEqual(@as(isize, 2), eng.dispatch(&[_]isize{ trapNum("G_ARGC"), 0, 0, 0, 0, 0 }));
    _ = eng.dispatch(&[_]isize{ trapNum("G_ARGV"), 1, fake.addr(300), 64, 0, 0 });
    try testing.expectEqualStrings("ut_weapon_lr", fake.data[300..312]);
}

test "usercmd is written into the VM segment" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);
    var rec = Recorder{ .buf = try testing.allocator.alloc(u8, 65536) };
    defer testing.allocator.free(rec.buf);
    var eng = Engine{ .vm = &fake.vm, .rec = &rec };
    eng.setUsercmd(3, .{ .serverTime = 1234, .angles = .{ 10, 20, 30 }, .forwardmove = 50, .upmove = 12 });
    try testing.expectEqual(@as(isize, 1), eng.dispatch(&[_]isize{ trapNum("G_GET_USERCMD"), 3, fake.addr(500), 0, 0, 0 }));
    try testing.expectEqual(@as(i32, 1234), fake.readI32(500));
    try testing.expectEqual(@as(i32, 20), fake.readI32(508)); // angles[1]
    try testing.expectEqual(@as(i8, 50), @as(i8, @bitCast(fake.data[521])));
    try testing.expectEqual(@as(i8, 12), @as(i8, @bitCast(fake.data[523])));
}

test "trace writes a well-formed trace_t for a free sweep" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);
    var rec = Recorder{ .buf = try testing.allocator.alloc(u8, 65536) };
    defer testing.allocator.free(rec.buf);
    var eng = Engine{ .vm = &fake.vm, .rec = &rec };
    // start (0,0,0) mins (-16,-16,-24) maxs (16,16,32) end (64,0,0) at 100..
    fake.writeF32x3(600, .{ 0, 0, 0 });
    fake.writeF32x3(620, .{ -16, -16, -24 });
    fake.writeF32x3(640, .{ 16, 16, 32 });
    fake.writeF32x3(660, .{ 64, 0, 0 });
    _ = eng.dispatch(&[_]isize{ trapNum("G_TRACE"), fake.addr(700), fake.addr(600), fake.addr(620), fake.addr(640), fake.addr(660) });
    // No world loaded → free sweep: fraction 1, endpos = end
    try testing.expectEqual(@as(f32, 1.0), fake.readF32(708));
    try testing.expectEqual(@as(f32, 64), fake.readF32(712 + 24 - 24)); // endpos[0] at +12
    try testing.expectEqual(@as(i32, 0), fake.readI32(700)); // allsolid
}

test "snapvector truncates to quarter units" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);
    var rec = Recorder{ .buf = try testing.allocator.alloc(u8, 65536) };
    defer testing.allocator.free(rec.buf);
    var eng = Engine{ .vm = &fake.vm, .rec = &rec };
    fake.writeF32x3(800, .{ 1.9, -1.9, 0.3 });
    _ = eng.dispatch(&[_]isize{ trapNum("G_SNAPVECTOR"), fake.addr(800), 0, 0, 0, 0 });
    try testing.expectEqual(@as(f32, 1.75), fake.readF32(800));
    try testing.expectEqual(@as(f32, -2.0), fake.readF32(804));
    try testing.expectEqual(@as(f32, 0.25), fake.readF32(808));
}

test "recorder captures the trap name for every call" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);
    var rec = Recorder{ .buf = try testing.allocator.alloc(u8, 65536) };
    defer testing.allocator.free(rec.buf);
    var eng = Engine{ .vm = &fake.vm, .rec = &rec };
    _ = eng.dispatch(&[_]isize{ trapNum("G_MILLISECONDS"), 0, 0, 0, 0, 0 });
    _ = eng.dispatch(&[_]isize{ 999, 0, 0, 0, 0, 0 });
    const t2 = rec.text();
    try testing.expect(std.mem.indexOf(u8, t2, "G_MILLISECONDS") != null);
    try testing.expect(std.mem.indexOf(u8, t2, "syscall999") != null);
}

test "trap101 memcpy builds the spawn-var pool, trap100 memset clears" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);
    var rec = Recorder{ .buf = try testing.allocator.alloc(u8, 65536) };
    defer testing.allocator.free(rec.buf);
    var eng = Engine{ .vm = &fake.vm, .rec = &rec };

    // src holds a token; dest is the spawn-var pool slot.
    fake.writeStr(200, "worldspawn"); // 10 chars + NUL = 11
    // trap101(dest=100, src=200, len=11) copies the token into the pool.
    _ = eng.dispatch(&[_]isize{ 101, 100, 200, 11, 0, 0 });
    try testing.expectEqualStrings("worldspawn", std.mem.sliceTo(fake.data[100..111], 0));

    // trap100(dest=300, fill=0, size=8) zeroes the region.
    fake.writeStr(300, "AAAAAAAA");
    _ = eng.dispatch(&[_]isize{ trapNum("TRAP_MEMSET"), 300, 0, 8, 0, 0 });
    try testing.expectEqual(@as(u8, 0), fake.data[300]);
    try testing.expectEqual(@as(u8, 0), fake.data[307]);
}

test "shared float traps round-trip the f32 bit pattern" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);
    var rec = Recorder{ .buf = try testing.allocator.alloc(u8, 65536) };
    defer testing.allocator.free(rec.buf);
    var eng = Engine{ .vm = &fake.vm, .rec = &rec };

    // sqrt(256) == 16
    const r = eng.dispatch(&[_]isize{ trapNum("TRAP_SQRT"), fbits(256.0), 0, 0, 0, 0 });
    try testing.expect(@abs(@as(f32, 16.0) - fval(r)) < 1e-5);

    // sin(0) == 0, cos(0) == 1
    try testing.expect(@abs(fval(eng.dispatch(&[_]isize{ trapNum("TRAP_SIN"), fbits(0.0), 0, 0, 0, 0 }))) < 1e-6);
    try testing.expect(@abs(@as(f32, 1.0) - fval(eng.dispatch(&[_]isize{ trapNum("TRAP_COS"), fbits(0.0), 0, 0, 0, 0 }))) < 1e-6);

    // atan2(1, 1) == pi/4
    try testing.expect(@abs(@as(f32, std.math.pi / 4.0) - fval(eng.dispatch(&[_]isize{ trapNum("TRAP_ATAN2"), fbits(1.0), fbits(1.0), 0, 0, 0 }))) < 1e-5);

    // floor(2.7) == 2, ceil(2.1) == 3
    try testing.expect(@abs(@as(f32, 2.0) - fval(eng.dispatch(&[_]isize{ trapNum("TRAP_FLOOR"), fbits(2.7), 0, 0, 0, 0 }))) < 1e-6);
    try testing.expect(@abs(@as(f32, 3.0) - fval(eng.dispatch(&[_]isize{ trapNum("TRAP_CEIL"), fbits(2.1), 0, 0, 0, 0 }))) < 1e-6);
}

test "TRAP_STRNCPY copies and NUL-pads to n" {
    var fake = FakeVm{};
    try fake.init();
    defer testing.allocator.free(fake.raw);
    var rec = Recorder{ .buf = try testing.allocator.alloc(u8, 65536) };
    defer testing.allocator.free(rec.buf);
    var eng = Engine{ .vm = &fake.vm, .rec = &rec };

    fake.writeStr(200, "func_breakable");
    // strncpy(dest=100, src=200, n=8): copies 7 chars + NUL, pads to 8.
    _ = eng.dispatch(&[_]isize{ trapNum("TRAP_STRNCPY"), 100, 200, 8, 0, 0 });
    try testing.expectEqualStrings("func_bre", fake.data[100..108]);
    try testing.expectEqual(@as(u8, 0), fake.data[108]);
}
