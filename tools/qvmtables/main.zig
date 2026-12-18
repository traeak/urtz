//! qvmtables — extract game data tables from Urban Terror QVM bytecode.
//!
//! Parses vm/qagame.qvm, vm/cgame.qvm, vm/ui.qvm and emits:
//!   - trap call map (syscall number -> trap name, from the engine headers)
//!   - cvar registrations (name, default, flags) from trap_Cvar_Register sites
//!   - a generated Zig data module
//!
//! Usage: qvmtables <qvm-dir> <repo-root> <out-dir>

const std = @import("std");

const Op = enum(u8) {
    undef = 0,
    ignore = 1,
    break_ = 2,
    enter = 3,
    leave = 4,
    call = 5,
    push = 6,
    pop = 7,
    const_ = 8,
    local = 9,
    jump = 10,
    eq = 11,
    ne = 12,
    lti = 13,
    lei = 14,
    gti = 15,
    gei = 16,
    ltu = 17,
    leu = 18,
    gtu = 19,
    geu = 20,
    eqf = 21,
    nef = 22,
    ltf = 23,
    lef = 24,
    gtf = 25,
    gef = 26,
    load1 = 27,
    load2 = 28,
    load4 = 29,
    store1 = 30,
    store2 = 31,
    store4 = 32,
    arg = 33,
    block_copy = 34,
    _,

    fn paramSize(self: Op) usize {
        return switch (self) {
            .enter, .leave, .const_, .local, .block_copy => 4,
            .eq, .ne, .lti, .lei, .gti, .gei, .ltu, .leu, .gtu, .geu, .eqf, .nef, .ltf, .lef, .gtf, .gef => 4,
            .arg => 1,
            else => 0,
        };
    }
};

const Instr = struct { op: u8, param: i32 };

const Qvm = struct {
    name: []const u8,
    instrs: []const Instr,
    data: []const u8,
    lit: []const u8,

    /// Resolve a VM data address to a NUL-terminated string, if it points into
    /// the data or literal segment.
    fn str(self: *const Qvm, addr: i32) ?[]const u8 {
        if (addr < 0) return null;
        const a: usize = @intCast(addr);
        const seg, const off = if (a < self.data.len)
            .{ self.data, a }
        else if (a - self.data.len < self.lit.len)
            .{ self.lit, a - self.data.len }
        else
            return null;
        var end = off;
        while (end < seg.len and seg[end] != 0) end += 1;
        if (end == off) return null;
        return seg[off..end];
    }

    /// Like `str`, but a valid address holding an immediate NUL yields
    /// the empty string instead of null.  Cvar defaults legitimately
    /// include `""` (sv_cheats, sv_mapname, g_redTeamList, ...); via
    /// `str` those were indistinguishable from an unresolvable pointer,
    /// so the `orelse "0"` fallback silently rewrote 13 of them.
    fn strAllowEmpty(self: *const Qvm, addr: i32) ?[]const u8 {
        if (addr < 0) return null;
        const a: usize = @intCast(addr);
        const seg, const off = if (a < self.data.len)
            .{ self.data, a }
        else if (a - self.data.len < self.lit.len)
            .{ self.lit, a - self.data.len }
        else
            return null;
        var end = off;
        while (end < seg.len and seg[end] != 0) end += 1;
        return seg[off..end];
    }
};

fn readQvm(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) !Qvm {
    const path = try std.fs.path.join(alloc, &.{ dir, try std.fmt.allocPrint(alloc, "{s}.qvm", .{name}) });
    const all = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 << 20));

    const rd = struct {
        fn u32le(b: []const u8, o: usize) u32 {
            return std.mem.readInt(u32, b[o..][0..4], .little);
        }
    };
    if (rd.u32le(all, 0) != 0x12721444) return error.BadMagic;
    const opcount = rd.u32le(all, 4);
    const codeoff = rd.u32le(all, 8);
    const codelen = rd.u32le(all, 12);
    const dataoff = rd.u32le(all, 16);
    const datalen = rd.u32le(all, 20);
    const litlen = rd.u32le(all, 24);
    if (codeoff + codelen > all.len or dataoff + datalen + litlen > all.len) return error.BadSegments;

    // Decode variable-length instructions sequentially into an indexed array.
    var instrs = std.ArrayList(Instr).initCapacity(alloc, opcount) catch return error.OutOfMemory;
    var p: usize = codeoff;
    const code_end = codeoff + codelen;
    while (instrs.items.len < opcount and p < code_end) {
        const op = all[p];
        p += 1;
        const ps: Op = @fromBackingInt(@intCast(op));
        var param: i32 = 0;
        if (ps.paramSize() == 4) {
            param = std.mem.readInt(i32, all[p..][0..4], .little);
        } else if (ps.paramSize() == 1) {
            param = all[p];
        }
        p += ps.paramSize();
        try instrs.append(alloc, .{ .op = op, .param = param });
    }
    if (instrs.items.len != opcount) return error.InstrCountMismatch;

    return .{
        .name = name,
        .instrs = try instrs.toOwnedSlice(alloc),
        .data = all[dataoff..][0..datalen],
        .lit = all[dataoff + datalen ..][0..litlen],
    };
}

/// Parse `NAME = value` / `NAME,` enumerators from a C header, restricted to a
/// prefix (G_, CG_, UI_). Returns name -> number.
fn parseEnum(alloc: std.mem.Allocator, header_text: []const u8, prefix: []const u8) !std.StringHashMap(i32) {
    var map = std.StringHashMap(i32).init(alloc);
    var next: i32 = 0;
    var it = std.mem.splitScalar(u8, header_text, '\n');
    while (it.next()) |line| {
        const clean = if (std.mem.indexOfScalar(u8, line, '/')) |c| line[0..c] else line;
        const t = std.mem.trim(u8, clean, " \t\r");
        if (t.len == 0 or !std.mem.startsWith(u8, t, prefix)) continue;
        var name_end: usize = 0;
        while (name_end < t.len and (std.ascii.isAlphanumeric(t[name_end]) or t[name_end] == '_')) name_end += 1;
        if (name_end == 0) continue;
        const rest = std.mem.trim(u8, t[name_end..], " \t\r");
        var value = next;
        if (std.mem.startsWith(u8, rest, "=")) {
            const vs = std.mem.trim(u8, rest[1..], " \t\r,");
            value = try std.fmt.parseInt(i32, vs, 10);
        } else if (!(rest.len == 0 or rest[0] == ',')) {
            continue;
        }
        try map.put(try alloc.dupe(u8, t[0..name_end]), value);
        next = value + 1;
    }
    return map;
}

const Cvar = struct {
    name: []const u8,
    default: []const u8,
    flags: i32,
    vm: []const u8,
};

/// One `bg_itemlist` entry (the UrT weapon/item definition table).  The QVM
/// stores each `char[]` field as a pointer into the literal segment; the table
/// has a fixed 17-word stride.  Field layout recovered empirically from the
/// cgame data segment (see `extractItemTable`).
const ItemDef = struct {
    name: []const u8, // ut_weapon_* / ut_item_*
    pickup_sound: ?[]const u8,
    model: ?[]const u8,
    model_hold: ?[]const u8,
    icon: ?[]const u8,
    icon_mono: ?[]const u8,
    ammo_icon: ?[]const u8,
    full_name: ?[]const u8,
    desc: ?[]const u8,
    item_type: i32, // +12: 1 = weapon, 6 = inventory item
    tag: i32, // +13: weapon number (WP_*) or ammo/item tag
};

/// The 17-word stride of the `bg_itemlist` table in the QVM data segment.
const ITEM_STRIDE: usize = 17;

/// One entry of the UrT cvar-definition table (stride 7 words in the qagame
/// data segment): `{ name, default, flags, 0, bool_field, 0, vmCvar_ptr }`.
/// This is the table the registration loop walks to `Cvar_Register` the
/// runtime-computed cvars that the static `CVAR_REGISTER` scan misses.
const CvarDef = struct {
    name: []const u8,
    default: []const u8,
    flags: i32,
};

/// CVAR flag names (q_shared.h:778+) for human-readable decoding.
const CVAR_FLAG_NAMES = [_]struct { bit: i32, name: []const u8 }{
    .{ .bit = 1, .name = "ARCHIVE" },
    .{ .bit = 2, .name = "USERINFO" },
    .{ .bit = 4, .name = "SERVERINFO" },
    .{ .bit = 8, .name = "SYSTEMINFO" },
    .{ .bit = 16, .name = "INIT" },
    .{ .bit = 32, .name = "LATCH" },
    .{ .bit = 64, .name = "ROM" },
    .{ .bit = 128, .name = "USER_CREATED" },
    .{ .bit = 256, .name = "TEMP" },
    .{ .bit = 512, .name = "CHEAT" },
    .{ .bit = 1024, .name = "NORESTART" },
    .{ .bit = 2048, .name = "SERVER_CREATED" },
};

/// Walk the stride-7 cvar-definition table and extract every entry whose name
/// resolves to a known cvar prefix.  Stops at the first non-matching slot.
fn extractCvarTable(alloc: std.mem.Allocator, qvm: *const Qvm) ![]CvarDef {
    var out = std.ArrayList(CvarDef).empty;
    const n = qvm.data.len / 4;
    // locate the table start: the first `sv_cheats` name pointer
    var start: ?usize = null;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (qvm.str(std.mem.readInt(i32, qvm.data[i * 4 ..][0..4], .little))) |s| {
            if (std.mem.eql(u8, s, "sv_cheats")) {
                start = i;
                break;
            }
        }
    }
    const s0 = start orelse return out.toOwnedSlice(alloc);
    i = s0;
    while (i + 6 < n) : (i += 7) {
        const nm = qvm.str(std.mem.readInt(i32, qvm.data[i * 4 ..][0..4], .little)) orelse break;
        const flags = std.mem.readInt(i32, qvm.data[(i + 2) * 4 ..][0..4], .little);
        // sanity: flags must be a small bitmask (filters the trailing false hits)
        if (flags < 0 or flags > 4095) break;
        const dfl = qvm.strAllowEmpty(std.mem.readInt(i32, qvm.data[(i + 1) * 4 ..][0..4], .little)) orelse "0";
        try out.append(alloc, .{ .name = nm, .default = dfl, .flags = flags });
    }
    return out.toOwnedSlice(alloc);
}

/// Append `s` to `out` with Zig string-literal escaping.
fn writeZigStr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(alloc, "\\\""),
        '\\' => try out.appendSlice(alloc, "\\\\"),
        '\r' => try out.appendSlice(alloc, "\\r"),
        '\n' => try out.appendSlice(alloc, "\\n"),
        '\t' => try out.appendSlice(alloc, "\\t"),
        else => try out.append(alloc, c),
    };
}

/// Append an optional Zig string literal (`null` or `"..."`).
fn writeZigOptStr(out: *std.ArrayList(u8), alloc: std.mem.Allocator, s: ?[]const u8) !void {
    if (s) |v| {
        try out.append(alloc, '"');
        try writeZigStr(out, alloc, v);
        try out.append(alloc, '"');
    } else {
        try out.appendSlice(alloc, "null");
    }
}

/// Locate and extract every `ut_*` item entry from a QVM's data segment.
fn extractItemTable(alloc: std.mem.Allocator, qvm: *const Qvm) ![]ItemDef {
    var out = std.ArrayList(ItemDef).empty;
    const n = qvm.data.len / 4;
    var i: usize = 0;
    while (i + ITEM_STRIDE <= n) : (i += 1) {
        const w = std.mem.readInt(i32, qvm.data[i * 4 ..][0..4], .little);
        const nm = qvm.str(w) orelse continue;
        if (!std.mem.startsWith(u8, nm, "ut_")) continue;
        // require the pickup-sound slot to resolve to a .wav (filters false hits)
        const pk = qvm.str(std.mem.readInt(i32, qvm.data[(i + 1) * 4 ..][0..4], .little));
        if (pk == null or std.mem.indexOf(u8, pk.?, ".wav") == null) continue;
        const get = struct {
            fn f(s: *const Qvm, idx: usize) ?[]const u8 {
                return s.str(std.mem.readInt(i32, s.data[idx * 4 ..][0..4], .little));
            }
        }.f;
        try out.append(alloc, .{
            .name = nm,
            .pickup_sound = pk,
            .model = get(qvm, i + 2),
            .model_hold = get(qvm, i + 3),
            .icon = get(qvm, i + 6),
            .icon_mono = get(qvm, i + 7),
            .ammo_icon = get(qvm, i + 8),
            .full_name = get(qvm, i + 9),
            .desc = get(qvm, i + 10),
            .item_type = std.mem.readInt(i32, qvm.data[(i + 12) * 4 ..][0..4], .little),
            .tag = std.mem.readInt(i32, qvm.data[(i + 13) * 4 ..][0..4], .little),
        });
        i += ITEM_STRIDE - 1; // skip the whole entry
    }
    return out.toOwnedSlice(alloc);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.arena.allocator();

    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 4) {
        std.debug.print("usage: qvmtables <qvm-dir> <repo-root> <out-dir>\n", .{});
        std.process.exit(1);
    }
    const qvm_dir, const repo, const out_dir = .{ args[1], args[2], args[3] };
    // Optional 4th arg: a qvmrec oracle trace.  When present, its recorded
    // `cvar: NAME = "DEFAULT" flags=N` lines are merged into cvar_defs so
    // the native module registers exactly what the QVM registers at boot —
    // including cvars registered through helper wrappers (e.g. the c_*
    // animation cvars) that neither the stride-7 table nor the direct
    // CVAR_REGISTER const-pattern scan can see.
    const oracle_trace: ?[]const u8 = if (args.len > 4) args[4] else null;

    const g_pub = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(alloc, &.{ repo, "code/game/g_public.h" }), alloc, .limited(4 << 20));
    const cg_pub = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(alloc, &.{ repo, "code/cgame/cg_public.h" }), alloc, .limited(4 << 20));
    const ui_pub = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(alloc, &.{ repo, "code/ui/ui_public.h" }), alloc, .limited(4 << 20));

    var g_sys = try parseEnum(alloc, g_pub, "G_");
    var cg_sys = try parseEnum(alloc, cg_pub, "CG_");
    var ui_sys = try parseEnum(alloc, ui_pub, "UI_");

    var cvars = std.ArrayList(Cvar).empty;
    var trap_calls = std.StringHashMap(usize).init(alloc);
    var cgame_qvm: ?Qvm = null;
    var qagame_qvm: ?Qvm = null;

    const vm_names = [_][]const u8{ "qagame", "cgame", "ui" };
    for (vm_names) |vn| {
        const qvm = try readQvm(alloc, io, qvm_dir, vn);
        if (std.mem.eql(u8, vn, "cgame")) cgame_qvm = qvm;
        if (std.mem.eql(u8, vn, "qagame")) qagame_qvm = qvm;
        const sysmap: *std.StringHashMap(i32) = if (std.mem.eql(u8, vn, "qagame"))
            &g_sys
        else if (std.mem.eql(u8, vn, "cgame")) &cg_sys else &ui_sys;

        for (qvm.instrs, 0..) |cur, i| {
            if (cur.op != @backingInt(Op.call) or i == 0) continue;
            const num_c = qvm.instrs[i - 1];
            if (num_c.op != @backingInt(Op.const_) or num_c.param >= 0) continue;
            const syscall_num = -num_c.param - 1;

            var found_name: ?[]const u8 = null;
            var sit = sysmap.iterator();
            while (sit.next()) |e| {
                if (e.value_ptr.* == syscall_num) {
                    found_name = e.key_ptr.*;
                    break;
                }
            }
            const tname = found_name orelse try alloc.print("syscall{d}", .{syscall_num});
            const key = try alloc.print("{s}:{s}", .{ vn, tname });
            const gop = try trap_calls.getOrPut(key);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;

            // trap_Cvar_Register(vmCvar, name, default, flags):
            //   i-1 CONST -N, i-2 ARG20, i-3 CONST flags, i-4 ARG16,
            //   i-5 CONST default, i-6 ARG12, i-7 CONST name, i-8 ARG8
            if (found_name) |tn| {
                if (std.mem.indexOf(u8, tn, "CVAR_REGISTER") != null and i >= 8) {
                    const name_c = qvm.instrs[i - 7];
                    const dfl_c = qvm.instrs[i - 5];
                    const flags_c = qvm.instrs[i - 3];
                    if (name_c.op == @backingInt(Op.const_) and
                        dfl_c.op == @backingInt(Op.const_) and
                        flags_c.op == @backingInt(Op.const_))
                    {
                        if (qvm.str(name_c.param)) |nm| {
                            if (qvm.strAllowEmpty(dfl_c.param)) |dfl| {
                                try cvars.append(alloc, .{ .name = nm, .default = dfl, .flags = flags_c.param, .vm = vn });
                            }
                        }
                    }
                }
            }
        }
    }

    try std.Io.Dir.cwd().createDirPath(io, out_dir);

    {
        var out = std.ArrayList(u8).empty;
        for (cvars.items) |c| {
            try out.appendSlice(alloc, try alloc.print("{s}\t{s}\t{s}\t{x}\n", .{ c.vm, c.name, c.default, c.flags }));
        }
        const f = try std.Io.Dir.createFileAbsolute(io, try std.fs.path.join(alloc, &.{ out_dir, "cvars.txt" }), .{});
        try f.writeStreamingAll(io, out.items);
        f.close(io);
    }
    {
        var out = std.ArrayList(u8).empty;
        var tit = trap_calls.iterator();
        while (tit.next()) |e| {
            try out.appendSlice(alloc, try alloc.print("{s}\t{d}\n", .{ e.key_ptr.*, e.value_ptr.* }));
        }
        const f = try std.Io.Dir.createFileAbsolute(io, try std.fs.path.join(alloc, &.{ out_dir, "traps.txt" }), .{});
        try f.writeStreamingAll(io, out.items);
        f.close(io);
    }

    {
        var out = std.ArrayList(u8).empty;
        try out.appendSlice(alloc,
            \\//! Generated by tools/qvmtables from Urban Terror 4.3 QVMs. Do not edit.
            \\
            \\pub const Cvar = struct {
            \\    vm: []const u8,
            \\    name: []const u8,
            \\    default: []const u8,
            \\    flags: u32,
            \\};
            \\
            \\pub const cvars = [_]Cvar{
            \\
        );
        for (cvars.items) |c| {
            try out.appendSlice(alloc, try alloc.print("    .{{ .vm = \"{s}\", .name = \"{s}\", .default = \"{s}\", .flags = 0x{x} }},\n", .{ c.vm, c.name, c.default, c.flags }));
        }
        try out.appendSlice(alloc, "\n};\n");
        const f = try std.Io.Dir.createFileAbsolute(io, try std.fs.path.join(alloc, &.{ out_dir, "game_tables.zig" }), .{});
        try f.writeStreamingAll(io, out.items);
        f.close(io);
    }

    std.debug.print("extracted {d} cvars, {d} distinct trap calls\n", .{ cvars.items.len, trap_calls.count() });

    // ---- weapon / item definition table (from cgame bg_itemlist) ----
    if (cgame_qvm) |*cq| {
        const items = try extractItemTable(alloc, cq);
        var out = std.ArrayList(u8).empty;
        try out.appendSlice(alloc,
            \\//! Generated by tools/qvmtables from Urban Terror 4.3 cgame bg_itemlist.
            \\//! Weapon / item definitions: names, models, icons, tags.  Per-shot
            \\//! damage is NOT a static table in UrT (it is code-embedded in the
            \\//! firing + distance-falloff path) and is intentionally omitted.
            \\//! Do not edit by hand.
            \\
            \\pub const ItemDef = struct {
            \\    name: []const u8,
            \\    pickup_sound: ?[]const u8,
            \\    model: ?[]const u8,
            \\    model_hold: ?[]const u8,
            \\    icon: ?[]const u8,
            \\    icon_mono: ?[]const u8,
            \\    ammo_icon: ?[]const u8,
            \\    full_name: ?[]const u8,
            \\    desc: ?[]const u8,
            \\    item_type: i32, // 1 = weapon, 6 = inventory item
            \\    tag: i32, // weapon number (WP_*) or ammo/item tag
            \\};
            \\
            \\pub const items = [_]ItemDef{
            \\    // bind-command pseudo-entries (ut_timeNudge, ut_radio, ...) are
            \\    // filtered out; only real weapons/items remain.
        );
        try out.appendSlice(alloc, "\n");
        var emitted: usize = 0;
        for (items) |it| {
            // skip the bind-command pseudo entries (no model, tag garbage)
            if (it.model == null) continue;
            try out.appendSlice(alloc, "    .{ .name = \"");
            try writeZigStr(&out, alloc, it.name);
            try out.appendSlice(alloc, "\", .pickup_sound = ");
            try writeZigOptStr(&out, alloc, it.pickup_sound);
            try out.appendSlice(alloc, ", .model = ");
            try writeZigOptStr(&out, alloc, it.model);
            try out.appendSlice(alloc, ", .model_hold = ");
            try writeZigOptStr(&out, alloc, it.model_hold);
            try out.appendSlice(alloc, ", .icon = ");
            try writeZigOptStr(&out, alloc, it.icon);
            try out.appendSlice(alloc, ", .icon_mono = ");
            try writeZigOptStr(&out, alloc, it.icon_mono);
            try out.appendSlice(alloc, ", .ammo_icon = ");
            try writeZigOptStr(&out, alloc, it.ammo_icon);
            try out.appendSlice(alloc, ", .full_name = ");
            try writeZigOptStr(&out, alloc, it.full_name);
            try out.appendSlice(alloc, ", .desc = ");
            try writeZigOptStr(&out, alloc, it.desc);
            try out.appendSlice(alloc, try alloc.print(", .item_type = {d}, .tag = {d} }},\n", .{ it.item_type, it.tag }));
            emitted += 1;
        }
        try out.appendSlice(alloc, "};\n");
        const f = try std.Io.Dir.createFileAbsolute(io, try std.fs.path.join(alloc, &.{ out_dir, "weapon_tables.zig" }), .{});
        try f.writeStreamingAll(io, out.items);
        f.close(io);
        std.debug.print("extracted {d} weapon/item definitions -> weapon_tables.zig\n", .{emitted});
    }

    // ---- cvar-definition table (round / objective tunables) ----
    if (qagame_qvm) |*aq| {
        var cdefs_list = std.ArrayList(CvarDef).empty;
        const static_defs = try extractCvarTable(alloc, aq);

        // The oracle trace records the QVM's real boot-time
        // registration ORDER, which the static stride-7 array does not
        // preserve: the c_* animation cvars are registered first at
        // runtime but sit near the end of the declaration table, and
        // sv_master1 / g_modversion / the c_* trio only appear via
        // helper wrappers the static scan cannot see.  So emit in trace
        // order and append any static-only entries afterwards.
        var emitted = std.StringHashMap(void).init(alloc);
        if (oracle_trace) |tpath| {
            const ttext = std.Io.Dir.cwd().readFileAlloc(io, tpath, alloc, .limited(1 << 26)) catch "";
            var it = std.mem.splitScalar(u8, ttext, '\n');
            while (it.next()) |line| {
                const t = std.mem.trim(u8, line, " \t");
                const pfx = "cvar: ";
                if (!std.mem.startsWith(u8, t, pfx)) continue;
                const rest = t[pfx.len..]; // NAME = "DEFAULT" flags=N
                const eq = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
                const nm = rest[0..eq];
                if (emitted.contains(nm)) continue;
                // default between the first pair of quotes
                const q1 = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
                const q2 = std.mem.indexOfScalar(u8, rest[q1 + 1 ..], '"') orelse continue;
                const dfl = rest[q1 + 1 .. q1 + 1 + q2];
                const fpos = std.mem.indexOf(u8, rest, "flags=") orelse continue;
                const flags = std.fmt.parseInt(i32, rest[fpos + 6 ..], 10) catch 0;
                try cdefs_list.append(alloc, .{ .name = try alloc.dupe(u8, nm), .default = try alloc.dupe(u8, dfl), .flags = @intCast(flags) });
                try emitted.put(nm, {});
            }
        }
        for (static_defs) |cd| {
            if (emitted.contains(cd.name)) continue;
            try cdefs_list.append(alloc, cd);
            try emitted.put(cd.name, {});
        }
        const cdefs = cdefs_list.items;
        var out = std.ArrayList(u8).empty;
        try out.appendSlice(alloc,
            \\//! Generated by tools/qvmtables from the Urban Terror 4.3 qagame
            \\//! cvar-definition table (stride-7: {name, default, flags, ...}).
            \\//! These are the tunable round / objective / gameplay parameters,
            \\//! including the runtime-loop-registered cvars the static
            \\//! CVAR_REGISTER scan cannot see.  Do not edit by hand.
            \\
            \\pub const CvarDef = struct {
            \\    name: []const u8,
            \\    default: []const u8,
            \\    flags: u32,
            \\};
            \\
            \\pub const cvar_defs = [_]CvarDef{
        );
        try out.appendSlice(alloc, "\n");
        for (cdefs) |cd| {
            try out.appendSlice(alloc, "    .{ .name = \"");
            try writeZigStr(&out, alloc, cd.name);
            try out.appendSlice(alloc, "\", .default = \"");
            try writeZigStr(&out, alloc, cd.default);
            try out.appendSlice(alloc, try alloc.print("\", .flags = 0x{x} }},\n", .{cd.flags}));
        }
        try out.appendSlice(alloc, "};\n");
        const f = try std.Io.Dir.createFileAbsolute(io, try std.fs.path.join(alloc, &.{ out_dir, "cvar_table.zig" }), .{});
        try f.writeStreamingAll(io, out.items);
        f.close(io);
        std.debug.print("extracted {d} cvar definitions -> cvar_table.zig\n", .{cdefs.len});
    }
}

// ---------------------------------------------------------------------------
// Tests — synthetic QVM data segment exercising the item-table extractor.
// ---------------------------------------------------------------------------

const test_alloc = std.testing.allocator;

test "extractItemTable finds a synthetic weapon entry" {
    // Build a literal segment with the strings, and a data segment with the
    // 17-word stride pointing into it.
    var lit = std.ArrayList(u8).empty;
    const add = struct {
        fn f(a: *std.ArrayList(u8), al: std.mem.Allocator, str: []const u8) !usize {
            const o = a.items.len;
            try a.appendSlice(al, str);
            try a.append(al, 0);
            return o;
        }
    }.f;
    const o_name = try add(&lit, test_alloc, "ut_weapon_test");
    const o_pickup = try add(&lit, test_alloc, "sound/misc/w_pkup.wav");
    const o_model = try add(&lit, test_alloc, "models/weapons2/test/test.md3");
    const o_hold = try add(&lit, test_alloc, "models/weapons2/test/test_hold.md3");
    const o_icon = try add(&lit, test_alloc, "icons/weapons/test");
    const o_icon_mono = try add(&lit, test_alloc, "icons/weapons_mono/test");
    const o_ammo_icon = try add(&lit, test_alloc, "icons/ammo/test");
    const o_full = try add(&lit, test_alloc, "Test Gun");
    const o_desc = try add(&lit, test_alloc, "A test gun");
    const lit_slice = lit.items;
    const datalen: usize = 17 * 4;
    var data = std.ArrayList(u8).empty;
    const ptrs = [17]i32{
        @intCast(datalen + o_name),
        @intCast(datalen + o_pickup),
        @intCast(datalen + o_model),
        @intCast(datalen + o_hold),
        0,
        0,
        @intCast(datalen + o_icon),
        @intCast(datalen + o_icon_mono),
        @intCast(datalen + o_ammo_icon),
        @intCast(datalen + o_full),
        @intCast(datalen + o_desc),
        0,
        1,
        42,
        0,
        0,
        0,
    };
    for (ptrs) |pp| try data.appendSlice(test_alloc, std.mem.asBytes(&pp));

    const qvm = Qvm{
        .name = "test",
        .instrs = &.{},
        .data = data.items,
        .lit = lit_slice,
    };
    defer lit.deinit(test_alloc);
    defer data.deinit(test_alloc);
    const items = try extractItemTable(test_alloc, &qvm);
    defer test_alloc.free(items);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("ut_weapon_test", items[0].name);
    try std.testing.expectEqualStrings("Test Gun", items[0].full_name.?);
    try std.testing.expectEqual(@as(i32, 42), items[0].tag);
    try std.testing.expectEqual(@as(i32, 1), items[0].item_type);
}

test "extractCvarTable walks the stride-7 table" {
    var lit = std.ArrayList(u8).empty;
    const add = struct {
        fn f(a: *std.ArrayList(u8), al: std.mem.Allocator, str: []const u8) !usize {
            const o = a.items.len;
            try a.appendSlice(al, str);
            try a.append(al, 0);
            return o;
        }
    }.f;
    const o_cheats = try add(&lit, test_alloc, "sv_cheats");
    const o_empty = try add(&lit, test_alloc, "");
    const o_name = try add(&lit, test_alloc, "g_RoundTime");
    const o_def = try add(&lit, test_alloc, "3");
    const lit_slice = lit.items;
    const datalen: usize = 14 * 4;
    var data = std.ArrayList(u8).empty;
    // entry 0: sv_cheats has an EMPTY default (a real "" in the QVM,
    // not a missing string) and must round-trip as "".
    // entry 1: g_RoundTime default "3" flags 5
    const ptrs = [14]i32{
        @intCast(datalen + o_cheats), @intCast(datalen + o_empty), 0, 0, 0, 0, 0,
        @intCast(datalen + o_name),   @intCast(datalen + o_def),   5, 0, 1, 0, 0,
    };
    for (ptrs) |pp| try data.appendSlice(test_alloc, std.mem.asBytes(&pp));
    defer lit.deinit(test_alloc);
    defer data.deinit(test_alloc);
    const qvm = Qvm{ .name = "t", .instrs = &.{}, .data = data.items, .lit = lit_slice };
    const defs = try extractCvarTable(test_alloc, &qvm);
    defer test_alloc.free(defs);
    try std.testing.expectEqual(@as(usize, 2), defs.len);
    try std.testing.expectEqualStrings("sv_cheats", defs[0].name);
    try std.testing.expectEqualStrings("", defs[0].default);
    try std.testing.expectEqualStrings("g_RoundTime", defs[1].name);
    try std.testing.expectEqualStrings("3", defs[1].default);
    try std.testing.expectEqual(@as(i32, 5), defs[1].flags);
}
