//! The cvars, in Zig (port of code/qcommon/cvar.c): the engine's and the
//! game's settings, found by name in any case, with what each may be set to
//! (read only, only at start, latched until a restart, only with cheats on),
//! what is sent where (userinfo, serverinfo, systeminfo), what is saved to
//! the config, and the console's commands for them.
//!
//! The same as the C, which src/qcommon/cmd_test.zig compares against, with
//! these bugs fixed the same way:
//!  - "set" counted each argument one short and without its space, so many
//!    short ones went past the end of its 1 KB buffer; and it read past an
//!    empty one.
//!  - cvar_restart cleared the cvars the user had made but left them in their
//!    hash chain, which it cut there: the cvars after them could no longer be
//!    found, and were made again as new ones.
//!  - Cvar_SetValue and toggle turned floats past an int's range (and NaN)
//!    into ints, which C leaves undefined: now they are what x86 made of them
//!    (not whole numbers, and not 0).
//!  - The hash of a name with bytes from 128 up went through tolower() with
//!    a negative value.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const cmd = @import("cmd.zig");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn va(format: [*:0]const u8, ...) [*c]u8;

const max_cvars = 2048;
const Cvar = c.cvar_t;

pub export var cvar_vars: [*c]Cvar = null;
pub export var cvar_cheats: [*c]Cvar = null;
pub export var cvar_modifiedFlags: c_int = 0;
pub export var cvar_indexes: [max_cvars]Cvar = std.mem.zeroes([max_cvars]Cvar);
pub export var cvar_numIndexes: c_int = 0;

var hash_table: [256][*c]Cvar = @splat(null);

fn hashOf(name: [*:0]const u8) usize {
    var hash: usize = 0;
    var i: usize = 0;
    while (name[i] != 0) : (i += 1) hash +%= @as(usize, std.ascii.toLower(name[i])) *% (i + 119);
    return hash & (hash_table.len - 1);
}

/// No \, " or ; in a name or a value from the console
fn valid(s: [*c]const u8) bool {
    if (s == null) return false;
    var p = s;
    while (p[0] != 0) : (p += 1) {
        if (p[0] == '\\' or p[0] == '"' or p[0] == ';') return false;
    }
    return true;
}

export fn Cvar_FindVar(var_name: [*c]const u8) [*c]Cvar {
    var v = hash_table[hashOf(var_name)];
    while (v != null) : (v = v.*.hashNext) {
        if (c.Q_stricmp(var_name, v.*.name) == 0) return v;
    }
    return null;
}

export fn Cvar_VariableValue(var_name: [*c]const u8) f32 {
    const v = Cvar_FindVar(var_name);
    return if (v == null) 0 else v.*.value;
}

export fn Cvar_VariableIntegerValue(var_name: [*c]const u8) c_int {
    const v = Cvar_FindVar(var_name);
    return if (v == null) 0 else v.*.integer;
}

pub export fn Cvar_VariableString(var_name: [*c]const u8) [*c]u8 {
    const v = Cvar_FindVar(var_name);
    return if (v == null) @constCast("") else v.*.string;
}

export fn Cvar_VariableStringBuffer(var_name: [*c]const u8, buffer: [*c]u8, bufsize: c_int) void {
    const v = Cvar_FindVar(var_name);
    if (v == null) buffer[0] = 0 else c.Q_strncpyz(buffer, v.*.string, bufsize);
}

export fn Cvar_Flags(var_name: [*c]const u8) c_int {
    const v = Cvar_FindVar(var_name);
    return if (v == null) @bitCast(@as(c_uint, c.CVAR_NONEXISTENT)) else v.*.flags;
}

export fn Cvar_CommandCompletion(callback: ?*const fn ([*c]const u8) callconv(.c) void) void {
    var v = cvar_vars;
    while (v != null) : (v = v.*.next) callback.?(v.*.name);
}

fn number(v: *Cvar) void {
    v.value = cast(f32, c.atof(v.string));
    v.integer = c.atoi(v.string);
}

/// The cvar, made with the value if it isn't there yet.  If it is, the
/// flags are added and the value stays (but a value latched takes effect,
/// and one the user set takes the given value as its default)
export fn Cvar_Get(var_name_in: [*c]const u8, var_value: [*c]const u8, flags: c_int) [*c]Cvar {
    if (var_name_in == null or var_value == null) Com_Error(c.ERR_FATAL, "Cvar_Get: NULL parameter");
    var var_name = var_name_in;
    if (!valid(var_name)) {
        Com_Printf("invalid cvar name string: %s\n", var_name);
        var_name = "BADNAME";
    }

    const found = Cvar_FindVar(var_name);
    if (found != null) {
        const v = found;
        // the user set it before the code asked for it: the code's value is
        // its default now
        if (v.*.flags & c.CVAR_USER_CREATED != 0 and flags & c.CVAR_USER_CREATED == 0 and var_value[0] != 0) {
            v.*.flags &= ~@as(c_int, c.CVAR_USER_CREATED);
            c.Z_Free(v.*.resetString);
            v.*.resetString = c.CopyString(var_value);
            // so what the game makes SERVERINFO goes to the clients
            cvar_modifiedFlags |= flags;
        }
        v.*.flags |= flags;
        // one default that isn't empty without a warning
        if (v.*.resetString[0] == 0) {
            c.Z_Free(v.*.resetString);
            v.*.resetString = c.CopyString(var_value);
        } else if (var_value[0] != 0 and c.strcmp(v.*.resetString, var_value) != 0) {
            Com_DPrintf("Warning: cvar \"%s\" given initial values: \"%s\" and \"%s\"\n", var_name, v.*.resetString, var_value);
        }
        // a latched value takes effect now
        if (v.*.latchedString != null) {
            const s = v.*.latchedString;
            v.*.latchedString = null; // or Cvar_Set2 would free it
            _ = set2(var_name, s, true);
            c.Z_Free(s);
        }
        return v;
    }

    if (max_cvars <= cvar_numIndexes) Com_Error(c.ERR_FATAL, "MAX_CVARS");
    const v = &cvar_indexes[cast(usize, cvar_numIndexes)];
    cvar_numIndexes += 1;
    v.name = c.CopyString(var_name);
    v.string = c.CopyString(var_value);
    v.modified = c.qtrue;
    v.modificationCount = 1;
    number(v);
    v.resetString = c.CopyString(var_value);

    v.next = cvar_vars;
    cvar_vars = v;

    v.flags = flags;
    // what kinds of cvars have changed (userinfo, archive, serverinfo, systeminfo)
    cvar_modifiedFlags |= v.flags;

    const h = hashOf(var_name);
    v.hashNext = hash_table[h];
    hash_table[h] = v;
    return v;
}

/// Sets a cvar, making it if it isn't there; without force, what may not be
/// set isn't, and a latched cvar takes the value at the next restart.  A
/// null value is the default
fn set2(var_name_in: [*c]const u8, value_in: [*c]const u8, force: bool) [*c]Cvar {
    var var_name = var_name_in;
    if (!valid(var_name)) {
        Com_Printf("invalid cvar name string: %s\n", var_name);
        var_name = "BADNAME";
    }

    const found = Cvar_FindVar(var_name);
    if (found == null) {
        if (value_in == null) return null;
        return Cvar_Get(var_name, value_in, if (force) 0 else c.CVAR_USER_CREATED);
    }
    const v = found;
    const value: [*c]const u8 = if (value_in == null) v.*.resetString else value_in;

    if (v.*.flags & c.CVAR_LATCH != 0 and v.*.latchedString != null) {
        if (c.strcmp(value, v.*.latchedString) == 0) return v;
    } else if (c.strcmp(value, v.*.string) == 0) {
        return v;
    }

    // what kinds of cvars have changed (userinfo, archive, serverinfo, systeminfo)
    cvar_modifiedFlags |= v.*.flags;

    if (!force) {
        if (v.*.flags & c.CVAR_ROM != 0) {
            Com_Printf("%s is read only.\n", var_name);
            return v;
        }
        if (v.*.flags & c.CVAR_INIT != 0) {
            Com_Printf("%s is write protected.\n", var_name);
            return v;
        }
        if (v.*.flags & c.CVAR_LATCH != 0) {
            if (v.*.latchedString != null) {
                if (c.strcmp(value, v.*.latchedString) == 0) return v;
                c.Z_Free(v.*.latchedString);
            } else {
                if (c.strcmp(value, v.*.string) == 0) return v;
            }
            Com_Printf("%s will be changed upon reloading.\n", var_name);
            v.*.latchedString = c.CopyString(value);
            v.*.modified = c.qtrue;
            v.*.modificationCount += 1;
            return v;
        }
        if (v.*.flags & c.CVAR_CHEAT != 0 and cvar_cheats.*.integer == 0) {
            Com_Printf("%s is cheat protected.\n", var_name);
            return v;
        }
    } else if (v.*.latchedString != null) {
        c.Z_Free(v.*.latchedString);
        v.*.latchedString = null;
    }

    if (c.strcmp(value, v.*.string) == 0) return v; // not changed

    v.*.modified = c.qtrue;
    v.*.modificationCount += 1;
    c.Z_Free(v.*.string);
    v.*.string = c.CopyString(value);
    number(v);
    return v;
}

export fn Cvar_Set2(var_name: [*c]const u8, value: [*c]const u8, force: c.qboolean) [*c]Cvar {
    return set2(var_name, value, force != 0);
}

export fn Cvar_Set(var_name: [*c]const u8, value: [*c]const u8) void {
    _ = set2(var_name, value, true);
}

export fn Cvar_SetLatched(var_name: [*c]const u8, value: [*c]const u8) void {
    _ = set2(var_name, value, false);
}

/// A whole number as one ("%i"); the rest, and what no int holds, as "%f"
export fn Cvar_SetValue(var_name: [*c]const u8, value: f32) void {
    var val: [32]u8 = undefined;
    if (-2147483648.0 <= value and value < 2147483648.0 and value == @trunc(value)) {
        c.Com_sprintf(&val, val.len, "%i", cast(c_int, value));
    } else {
        c.Com_sprintf(&val, val.len, "%f", @as(f64, value));
    }
    Cvar_Set(var_name, &val);
}

export fn Cvar_Reset(var_name: [*c]const u8) void {
    _ = set2(var_name, null, false);
}

export fn Cvar_ForceReset(var_name: [*c]const u8) void {
    _ = set2(var_name, null, true);
}

/// The cheat cvars back to their defaults (latched values dropped)
export fn Cvar_SetCheatState() void {
    var v = cvar_vars;
    while (v != null) : (v = v.*.next) {
        if (v.*.flags & c.CVAR_CHEAT == 0) continue;
        if (v.*.latchedString != null) {
            c.Z_Free(v.*.latchedString);
            v.*.latchedString = null;
        }
        if (c.strcmp(v.*.resetString, v.*.string) != 0) Cvar_Set(v.*.name, v.*.resetString);
    }
}

/// A cvar's name as a command: prints it, or with a value sets it
pub export fn Cvar_Command() c.qboolean {
    const v = Cvar_FindVar(cmd.Cmd_Argv(0));
    if (v == null) return c.qfalse;

    if (cmd.Cmd_Argc() == 1) {
        Com_Printf("\"%s\" is:\"%s^7\"", v.*.name, v.*.string);
        if (v.*.flags & c.CVAR_ROM == 0) {
            if (c.Q_stricmp(v.*.string, v.*.resetString) == 0) {
                Com_Printf(", the default");
            } else {
                Com_Printf(" default:\"%s^7\"", v.*.resetString);
            }
        }
        Com_Printf("\n");
        if (v.*.latchedString != null) Com_Printf("latched: \"%s\"\n", v.*.latchedString);
        return c.qtrue;
    }

    // set as the console may (not forced)
    _ = set2(v.*.name, cmd.Cmd_Argv(1), false);
    return c.qtrue;
}

/// toggle <cvar>: 1 for what is 0 as an int, else 0
export fn Cvar_Toggle_f() callconv(.c) void {
    if (cmd.Cmd_Argc() != 2) {
        Com_Printf("Usage: toggle <variable>\n");
        return;
    }
    const f = Cvar_VariableValue(cmd.Cmd_Argv(1));
    const v: c_int = @intFromBool(-1.0 < f and f < 1.0);
    _ = set2(cmd.Cmd_Argv(1), va("%i", v), false);
}

/// set <cvar> <value...>: sets (or makes) a cvar from the console, the
/// arguments after the name joined by spaces, as far as they fit
export fn Cvar_Set_f() callconv(.c) void {
    const argc = cmd.Cmd_Argc();
    if (argc < 3) {
        Com_Printf("Usage: set <variable> <value>\n");
        return;
    }
    var combined: [c.MAX_STRING_TOKENS]u8 = undefined;
    combined[0] = 0;
    var l: usize = 0;
    var i: c_int = 2;
    while (i < argc) : (i += 1) {
        const len = std.mem.len(cmd.Cmd_Argv(i)) + 1; // with the space after it
        if (c.MAX_STRING_TOKENS - 2 <= l + len) break;
        c.Q_strcat(&combined, combined.len, cmd.Cmd_Argv(i));
        if (i != argc - 1) c.Q_strcat(&combined, combined.len, " ");
        l += len;
    }
    _ = set2(cmd.Cmd_Argv(1), &combined, false);
}

/// setu, sets and seta: set, and the cvar becomes userinfo, serverinfo or
/// saved to the config
fn setWith(usage: [*:0]const u8, flag: c_int) void {
    if (cmd.Cmd_Argc() != 3) {
        Com_Printf(usage);
        return;
    }
    Cvar_Set_f();
    const v = Cvar_FindVar(cmd.Cmd_Argv(1));
    if (v == null) return;
    v.*.flags |= flag;
}

export fn Cvar_SetU_f() callconv(.c) void {
    setWith("Usage: setu <variable> <value>\n", c.CVAR_USERINFO);
}

export fn Cvar_SetS_f() callconv(.c) void {
    setWith("Usage: sets <variable> <value>\n", c.CVAR_SERVERINFO);
}

export fn Cvar_SetA_f() callconv(.c) void {
    setWith("Usage: seta <variable> <value>\n", c.CVAR_ARCHIVE);
}

export fn Cvar_Reset_f() callconv(.c) void {
    if (cmd.Cmd_Argc() != 2) {
        Com_Printf("Usage: reset <variable>\n");
        return;
    }
    Cvar_Reset(cmd.Cmd_Argv(1));
}

/// "seta name "value"" for each archived cvar (its latched value if it has
/// one), but the cd key
export fn Cvar_WriteVariables(f: c.fileHandle_t) void {
    var buffer: [1024]u8 = undefined;
    var v = cvar_vars;
    while (v != null) : (v = v.*.next) {
        if (c.Q_stricmp(v.*.name, "cl_cdkey") == 0) continue;
        if (v.*.flags & c.CVAR_ARCHIVE == 0) continue;
        // the latched value, even before it takes effect
        const value = if (v.*.latchedString != null) v.*.latchedString else v.*.string;
        if (buffer.len < std.mem.len(v.*.name) + std.mem.len(value) + 10) {
            Com_Printf("^3WARNING: value of variable \"%s\" too long to write to file\n", v.*.name);
            continue;
        }
        c.Com_sprintf(&buffer, buffer.len, "seta %s \"%s\"\n", v.*.name, value);
        _ = c.FS_Write(&buffer, cast(c_int, std.mem.len(@as([*:0]u8, @ptrCast(&buffer)))), f);
    }
}

/// cvarlist [filter]: each with its flags (but the recovery password)
export fn Cvar_List_f() callconv(.c) void {
    const match: [*c]u8 = if (1 < cmd.Cmd_Argc()) cmd.Cmd_Argv(1) else null;
    var i: c_int = 0;
    var v = cvar_vars;
    while (v != null) : ({
        v = v.*.next;
        i += 1; // all of them, shown or not
    }) {
        if (match != null and c.Com_Filter(match, v.*.name, c.qfalse) == 0) continue;
        if (c.strcmp(v.*.name, "rconRecoveryPassword") == 0) continue;
        const flags = [_]struct { c_int, [*:0]const u8 }{
            .{ c.CVAR_SERVERINFO, "S" }, .{ c.CVAR_USERINFO, "U" }, .{ c.CVAR_ROM, "R" },   .{ c.CVAR_INIT, "I" },
            .{ c.CVAR_ARCHIVE, "A" },    .{ c.CVAR_LATCH, "L" },    .{ c.CVAR_CHEAT, "C" },
        };
        for (flags) |fl| Com_Printf(if (v.*.flags & fl[0] != 0) fl[1] else " ");
        Com_Printf(" %s \"%s\"\n", v.*.name, v.*.string);
    }
    Com_Printf("\n%i total cvars\n", i);
    Com_Printf("%i cvar indexes\n", cvar_numIndexes);
}

/// cvar_restart: every cvar back to its default, but those read only, set
/// at start or kept over a restart; those the user made go
pub export fn Cvar_Restart_f() callconv(.c) void {
    var prev: *[*c]Cvar = &cvar_vars;
    while (prev.* != null) {
        const v = prev.*;
        // not the read only ones: the modules talk through some (com_cl_running)
        if (v.*.flags & (c.CVAR_ROM | c.CVAR_INIT | c.CVAR_NORESTART) != 0) {
            prev = &v.*.next;
            continue;
        }
        if (v.*.flags & c.CVAR_USER_CREATED != 0) {
            prev.* = v.*.next;
            // out of its hash chain too, which it would otherwise cut
            var link: *[*c]Cvar = &hash_table[hashOf(v.*.name)];
            while (link.* != null) : (link = &link.*.*.hashNext) {
                if (link.* == v) {
                    link.* = v.*.hashNext;
                    break;
                }
            }
            if (v.*.name != null) c.Z_Free(v.*.name);
            if (v.*.string != null) c.Z_Free(v.*.string);
            if (v.*.latchedString != null) c.Z_Free(v.*.latchedString);
            if (v.*.resetString != null) c.Z_Free(v.*.resetString);
            // its index can't be taken back: cleared, it stays unused
            v.* = std.mem.zeroes(Cvar);
            continue;
        }
        Cvar_Set(v.*.name, v.*.resetString);
        prev = &v.*.next;
    }
}

var info: [c.MAX_INFO_STRING]u8 = undefined;

/// What the last info string was made of.  The game asks for the server's a
/// few times a frame, and putting a pair into a string means looking through
/// those it has: 0.3 ms with an i7-5500U.
const Made = struct {
    const Of = struct { cvar: *const Cvar, count: c_int };
    bit: c_int = 0,
    of: [128]Of = undefined,
    len: usize = 0,
    text: [c.MAX_INFO_STRING]u8 = undefined,

    /// Whether the same cvars are as they were.  (An index isn't used twice,
    /// and a cvar's modificationCount only grows.)
    fn same(m: *const Made, bit: c_int) bool {
        if (bit == 0 or m.bit != bit) return false;
        var n: usize = 0;
        var v = cvar_vars;
        while (v != null) : (v = v.*.next) {
            if (v.*.flags & bit == 0) continue;
            if (m.len <= n or m.of[n].cvar != @as(*const Cvar, v) or m.of[n].count != v.*.modificationCount) return false;
            n += 1;
        }
        return n == m.len;
    }
};
var made: Made = .{};

/// The cvars with the flag, as an info string
export fn Cvar_InfoString(bit: c_int) [*c]u8 {
    // (a copy each time: what is given out may be written to)
    if (made.same(bit)) {
        const len = std.mem.len(@as([*:0]const u8, @ptrCast(&made.text)));
        @memcpy(info[0 .. len + 1], made.text[0 .. len + 1]);
        return &info;
    }
    made.bit = 0;
    info[0] = 0;
    var n: usize = 0;
    var keep = true;
    var v = cvar_vars;
    while (v != null) : (v = v.*.next) {
        if (v.*.flags & bit == 0) continue;
        // (what doesn't fit is said each time)
        if (c.Info_SetValueForKey(&info, v.*.name, v.*.string) != 0 or made.of.len <= n) {
            keep = false;
        } else {
            made.of[n] = .{ .cvar = v, .count = v.*.modificationCount };
            n += 1;
        }
    }
    if (keep) {
        made.len = n;
        made.text = info;
        made.bit = bit;
    }
    return &info;
}

var info_big: [c.BIG_INFO_STRING]u8 = undefined;

/// The same, as a big one (CS_SYSTEMINFO)
export fn Cvar_InfoString_Big(bit: c_int) [*c]u8 {
    info_big[0] = 0;
    var v = cvar_vars;
    while (v != null) : (v = v.*.next) {
        if (v.*.flags & bit != 0) _ = c.Info_SetValueForKey_Big(&info_big, v.*.name, v.*.string);
    }
    return &info_big;
}

export fn Cvar_InfoStringBuffer(bit: c_int, buff: [*c]u8, buffsize: c_int) void {
    c.Q_strncpyz(buff, Cvar_InfoString(bit), buffsize);
}

/// Cvar_Get for the VMs: they get the cvar's index and a copy of it
/// (vmCvar is in the VM's memory, so it may not be aligned)
export fn Cvar_Register(vmCvar: ?*align(1) c.vmCvar_t, varName: [*c]const u8, defaultValue: [*c]const u8, flags: c_int) void {
    const cv = Cvar_Get(varName, defaultValue, flags);
    const vc = vmCvar orelse return;
    vc.handle = cast(c_int, cv - @as([*c]Cvar, &cvar_indexes));
    vc.modificationCount = -1;
    Cvar_Update(vc);
}

/// A VM's copy of a cvar, brought up to date
export fn Cvar_Update(vmCvar: *align(1) c.vmCvar_t) void {
    if (@as(c_uint, @bitCast(cvar_numIndexes)) <= @as(c_uint, @bitCast(vmCvar.handle))) {
        Com_Error(c.ERR_DROP, "Cvar_Update: handle out of range");
    }
    const cv = &cvar_indexes[cast(usize, vmCvar.handle)];
    if (cv.modificationCount == vmCvar.modificationCount) return;
    if (cv.string == null) return; // cleared by a cvar_restart

    vmCvar.modificationCount = cv.modificationCount;
    const len = std.mem.len(cv.string);
    if (c.MAX_CVAR_VALUE_STRING < len + 1) {
        Com_Error(c.ERR_DROP, "Cvar_Update: src %s length %d exceeds MAX_CVAR_VALUE_STRING", cv.string, cast(c_int, len));
    }
    c.Q_strncpyz(&vmCvar.string, cv.string, c.MAX_CVAR_VALUE_STRING);
    vmCvar.value = cv.value;
    vmCvar.integer = cv.integer;
}

/// cvarsearch <part>: the cvars with it in their name, with their defaults
/// if they differ
export fn Cvar_Search_f() callconv(.c) void {
    if (cmd.Cmd_Argc() != 2) {
        Com_Printf("Usage: cvarsearch <variable>\n");
        return;
    }
    var v = cvar_vars;
    while (v != null) : (v = v.*.next) {
        if (c.Q_strisub(v.*.name, cmd.Cmd_Argv(1)) == 0) continue;
        if (c.Q_stricmp(v.*.string, v.*.resetString) != 0) {
            Com_Printf("^3%s  ^7'%s^7' [default='^5%s^7']\n", v.*.name, v.*.string, v.*.resetString);
        } else {
            Com_Printf("^3%s  ^7'%s^7'\n", v.*.name, v.*.string);
        }
    }
}

comptime {
    if (@import("builtin").is_test) @export(&testReset, .{ .name = "cvar_zig_reset" });
}
fn testReset() callconv(.c) void {
    cvar_vars = null;
    cvar_cheats = null;
    cvar_modifiedFlags = 0;
    cvar_indexes = std.mem.zeroes(@TypeOf(cvar_indexes));
    cvar_numIndexes = 0;
    made.bit = 0;
    hash_table = @splat(null);
}

export fn Cvar_Init() void {
    cvar_cheats = Cvar_Get("sv_cheats", "1", c.CVAR_ROM | c.CVAR_SYSTEMINFO);
    cmd.Cmd_AddCommand("toggle", &Cvar_Toggle_f);
    cmd.Cmd_AddCommand("set", &Cvar_Set_f);
    cmd.Cmd_AddCommand("sets", &Cvar_SetS_f);
    cmd.Cmd_AddCommand("setu", &Cvar_SetU_f);
    cmd.Cmd_AddCommand("seta", &Cvar_SetA_f);
    cmd.Cmd_AddCommand("reset", &Cvar_Reset_f);
    cmd.Cmd_AddCommand("cvarlist", &Cvar_List_f);
    cmd.Cmd_AddCommand("cvar_restart", &Cvar_Restart_f);
    cmd.Cmd_AddCommand("cvarsearch", &Cvar_Search_f);
}
