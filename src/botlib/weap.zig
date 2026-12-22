//! The bot library's weapon AI (be_ai_weap.c): the weapons and projectiles
//! read from the weapon config (weapons.c), and for each bot a state with
//! its weapon weights, from which the best weapon to fight with is chosen.
//!
//! Faults of the C, fixed here and in the C (tested in ai_test.zig):
//!  - the weapon number one past the last was taken as valid (read past the
//!    weapons), and any number with no weapon config read address 0;
//!  - weights that failed to load (or with no weapon config) left the
//!    state's weights and index freed but kept, and freed again later;
//!  - weights loaded with no weapon config had no index, which choosing a
//!    weapon later read;
//!  - a config name of 64 characters or more was kept without its end, and
//!    sizes too large for memory gave no block, which was written to (and
//!    where an unsigned long is 32 bits, Windows and 32-bit, a size past
//!    it wrapped to a small block).

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

const MAX_PATH = c.MAX_QPATH;

const WeaponConfig = extern struct {
    numweapons: c_int,
    numprojectiles: c_int,
    projectileinfo: [*c]c.projectileinfo_t,
    weaponinfo: [*c]c.weaponinfo_t,
};

const WeaponState = extern struct {
    weaponweightconfig: ?*c.weightconfig_t,
    weaponweightindex: [*c]c_int,
};

var botweaponstates: [c.MAX_CLIENTS + 1]?*WeaponState = @splat(null);
var weaponconfig: ?*WeaponConfig = null;

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn field(comptime T: type, comptime name: [:0]const u8, comptime fname: []const u8, t: c_int, n: c_int) c.fielddef_t {
    return .{ .name = @constCast(name.ptr), .offset = @offsetOf(T, fname), .type = t, .maxarray = n, .floatmin = 0, .floatmax = 0, .substruct = null };
}

fn wf(comptime name: [:0]const u8, t: c_int) c.fielddef_t {
    return field(c.weaponinfo_t, name, name, t, 0);
}

fn pf(comptime name: [:0]const u8, t: c_int) c.fielddef_t {
    return field(c.projectileinfo_t, name, name, t, 0);
}

const none = std.mem.zeroes(c.fielddef_t);

var weaponinfo_fields = [_]c.fielddef_t{
    wf("number", c.FT_INT),
    wf("name", c.FT_STRING),
    wf("level", c.FT_INT),
    wf("model", c.FT_STRING),
    wf("weaponindex", c.FT_INT),
    wf("flags", c.FT_INT),
    wf("projectile", c.FT_STRING),
    wf("numprojectiles", c.FT_INT),
    wf("hspread", c.FT_FLOAT),
    wf("vspread", c.FT_FLOAT),
    wf("speed", c.FT_FLOAT),
    wf("acceleration", c.FT_FLOAT),
    field(c.weaponinfo_t, "recoil", "recoil", c.FT_FLOAT | c.FT_ARRAY, 3),
    field(c.weaponinfo_t, "offset", "offset", c.FT_FLOAT | c.FT_ARRAY, 3),
    field(c.weaponinfo_t, "angleoffset", "angleoffset", c.FT_FLOAT | c.FT_ARRAY, 3),
    wf("extrazvelocity", c.FT_FLOAT),
    wf("ammoamount", c.FT_INT),
    wf("ammoindex", c.FT_INT),
    wf("activate", c.FT_FLOAT),
    wf("reload", c.FT_FLOAT),
    wf("spinup", c.FT_FLOAT),
    wf("spindown", c.FT_FLOAT),
    none,
};

var projectileinfo_fields = [_]c.fielddef_t{
    pf("name", c.FT_STRING),
    pf("model", c.FT_STRING),
    pf("flags", c.FT_INT),
    pf("gravity", c.FT_FLOAT),
    pf("damage", c.FT_INT),
    pf("radius", c.FT_FLOAT),
    pf("visdamage", c.FT_INT),
    pf("damagetype", c.FT_INT),
    pf("healthinc", c.FT_INT),
    pf("push", c.FT_FLOAT),
    pf("detonation", c.FT_FLOAT),
    pf("bounce", c.FT_FLOAT),
    pf("bouncefric", c.FT_FLOAT),
    pf("bouncestop", c.FT_FLOAT),
    none,
};

var weaponinfo_struct = c.structdef_t{ .size = @sizeOf(c.weaponinfo_t), .fields = &weaponinfo_fields };
var projectileinfo_struct = c.structdef_t{ .size = @sizeOf(c.projectileinfo_t), .fields = &projectileinfo_fields };

/// (int) of a float as x86 does it: out of range (or NaN), the lowest int
pub fn toInt(f: f32) c_int {
    if (f != f or f <= -2147483649.0 or 2147483648.0 <= f) return std.math.minInt(c_int);
    return cast(c_int, f);
}

fn validWeaponNumber(weaponnum: c_int) bool {
    // (the C read address 0 with no config)
    const wc = weaponconfig orelse return false;
    // (and took the number one past the last)
    if (weaponnum <= 0 or wc.numweapons <= weaponnum) {
        c.botimport.Print.?(c.PRT_ERROR, str("weapon number out of range\n"));
        return false;
    }
    return true;
}

fn stateFromHandle(handle: c_int) ?*WeaponState {
    if (handle <= 0 or c.MAX_CLIENTS < handle) {
        c.botimport.Print.?(c.PRT_FATAL, str("move state handle %d out of range\n"), handle);
        return null;
    }
    return botweaponstates[cast(usize, handle)] orelse {
        c.botimport.Print.?(c.PRT_FATAL, str("invalid move state %d\n"), handle);
        return null;
    };
}

fn maxValue(comptime name: []const u8) c_int {
    var v = toInt(c.LibVarValue(str(name), str("32")));
    if (v < 0) {
        c.botimport.Print.?(c.PRT_ERROR, str(name ++ " = %d\n"), v);
        v = 32;
        c.LibVarSet(str(name), str("32"));
    }
    return v;
}

fn loadWeaponConfig(filename: [*c]u8) ?*WeaponConfig {
    var token: c.token_t = undefined;
    var path: [MAX_PATH]u8 = undefined;
    const max_weaponinfo = maxValue("max_weaponinfo");
    const max_projectileinfo = maxValue("max_projectileinfo");
    // (the C left a name of MAX_PATH or more without its end)
    c.Q_strncpyz(&path, filename, MAX_PATH);
    c.PC_SetBaseFolder(str(c.BOTFILESBASEFOLDER));
    const source: *c.source_t = c.LoadSourceFile(&path) orelse {
        c.botimport.Print.?(c.PRT_ERROR, str("counldn't load %s\n"), &path);
        return null;
    };
    // (in 64 bits: where an unsigned long is 32, Windows and 32-bit, the C's
    // size wrapped to a small block; past an int there is none)
    const size: u64 = @sizeOf(WeaponConfig) + cast(u64, max_weaponinfo) * @sizeOf(c.weaponinfo_t) +
        cast(u64, max_projectileinfo) * @sizeOf(c.projectileinfo_t);
    const got = if (std.math.maxInt(c_int) < size) null else c.GetClearedHunkMemory(cast(c_ulong, size));
    const block: [*]u8 = @ptrCast(got orelse {
        // (the C wrote to the block it didn't get)
        c.botimport.Print.?(c.PRT_ERROR, str("no memory for %d weapons and %d projectiles\n"), max_weaponinfo, max_projectileinfo);
        c.FreeSource(source);
        return null;
    });
    const wc: *WeaponConfig = @ptrCast(@alignCast(block));
    wc.weaponinfo = @ptrCast(@alignCast(block + @sizeOf(WeaponConfig)));
    wc.projectileinfo = @ptrCast(@alignCast(@as([*]u8, @ptrCast(wc.weaponinfo)) + cast(usize, max_weaponinfo) * @sizeOf(c.weaponinfo_t)));
    wc.numweapons = max_weaponinfo;
    wc.numprojectiles = 0;
    while (c.PC_ReadToken(source, &token) != 0) {
        if (c.strcmp(&token.string, "weaponinfo") == 0) {
            var weaponinfo = std.mem.zeroes(c.weaponinfo_t);
            if (c.ReadStructure(source, &weaponinfo_struct, @ptrCast(&weaponinfo)) == 0) {
                c.FreeMemory(wc);
                c.FreeSource(source);
                return null;
            }
            if (weaponinfo.number < 0 or max_weaponinfo <= weaponinfo.number) {
                c.botimport.Print.?(c.PRT_ERROR, str("weapon info number %d out of range in %s\n"), weaponinfo.number, &path);
                c.FreeMemory(wc);
                c.FreeSource(source);
                return null;
            }
            wc.weaponinfo[cast(usize, weaponinfo.number)] = weaponinfo;
            wc.weaponinfo[cast(usize, weaponinfo.number)].valid = c.qtrue;
        } else if (c.strcmp(&token.string, "projectileinfo") == 0) {
            if (max_projectileinfo <= wc.numprojectiles) {
                c.botimport.Print.?(c.PRT_ERROR, str("more than %d projectiles defined in %s\n"), max_projectileinfo, &path);
                c.FreeMemory(wc);
                c.FreeSource(source);
                return null;
            }
            const p = &wc.projectileinfo[cast(usize, wc.numprojectiles)];
            p.* = std.mem.zeroes(c.projectileinfo_t);
            if (c.ReadStructure(source, &projectileinfo_struct, @ptrCast(p)) == 0) {
                c.FreeMemory(wc);
                c.FreeSource(source);
                return null;
            }
            wc.numprojectiles += 1;
        } else {
            c.botimport.Print.?(c.PRT_ERROR, str("unknown definition %s in %s\n"), &token.string, &path);
            c.FreeMemory(wc);
            c.FreeSource(source);
            return null;
        }
    }
    c.FreeSource(source);
    // the weapons get their projectiles
    for (0..cast(usize, wc.numweapons)) |i| {
        const w = &wc.weaponinfo[i];
        if (w.valid == 0) continue;
        if (w.name[0] == 0) {
            c.botimport.Print.?(c.PRT_ERROR, str("weapon %d has no name in %s\n"), cast(c_int, i), &path);
            c.FreeMemory(wc);
            return null;
        }
        if (w.projectile[0] == 0) {
            c.botimport.Print.?(c.PRT_ERROR, str("weapon %s has no projectile in %s\n"), &w.name, &path);
            c.FreeMemory(wc);
            return null;
        }
        const found = for (wc.projectileinfo[0..cast(usize, wc.numprojectiles)]) |*p| {
            if (c.strcmp(&p.name, &w.projectile) == 0) {
                w.proj = p.*;
                break true;
            }
        } else false;
        if (!found) {
            c.botimport.Print.?(c.PRT_ERROR, str("weapon %s uses undefined projectile in %s\n"), &w.name, &path);
            c.FreeMemory(wc);
            return null;
        }
    }
    if (wc.numweapons == 0) c.botimport.Print.?(c.PRT_WARNING, str("no weapon info loaded\n"));
    c.botimport.Print.?(c.PRT_MESSAGE, str("loaded %s\n"), &path);
    return wc;
}

fn weaponWeightIndex(wwc: *c.weightconfig_t, wc: *WeaponConfig) [*c]c_int {
    const n: usize = cast(usize, wc.numweapons);
    const index: [*c]c_int = @ptrCast(@alignCast(c.GetClearedMemory(cast(c_ulong, @sizeOf(c_int) * n))));
    for (0..n) |i| index[i] = c.FindFuzzyWeight(wwc, &wc.weaponinfo[i].name);
    return index;
}

fn freeWeaponWeights(weaponstate: c_int) void {
    const ws = stateFromHandle(weaponstate) orelse return;
    // (the C kept them, freed, for the next time)
    if (ws.weaponweightconfig) |w| c.FreeWeightConfig(w);
    ws.weaponweightconfig = null;
    if (ws.weaponweightindex != null) c.FreeMemory(ws.weaponweightindex);
    ws.weaponweightindex = null;
}

export fn BotLoadWeaponWeights(weaponstate: c_int, filename: [*c]u8) c_int {
    const ws = stateFromHandle(weaponstate) orelse return c.BLERR_CANNOTLOADWEAPONWEIGHTS;
    freeWeaponWeights(weaponstate);
    ws.weaponweightconfig = c.ReadWeightConfig(filename);
    const wwc = ws.weaponweightconfig orelse {
        c.botimport.Print.?(c.PRT_FATAL, str("couldn't load weapon config %s\n"), filename);
        return c.BLERR_CANNOTLOADWEAPONWEIGHTS;
    };
    const wc = weaponconfig orelse return c.BLERR_CANNOTLOADWEAPONCONFIG;
    ws.weaponweightindex = weaponWeightIndex(wwc, wc);
    return c.BLERR_NOERROR;
}

export fn BotGetWeaponInfo(weaponstate: c_int, weapon: c_int, weaponinfo: *c.weaponinfo_t) void {
    if (!validWeaponNumber(weapon)) return;
    _ = stateFromHandle(weaponstate) orelse return;
    const wc = weaponconfig orelse return;
    weaponinfo.* = wc.weaponinfo[cast(usize, weapon)];
}

export fn BotChooseBestFightWeapon(weaponstate: c_int, inventory: [*c]c_int) c_int {
    const ws = stateFromHandle(weaponstate) orelse return 0;
    const wc = weaponconfig orelse return 0;
    const wwc = ws.weaponweightconfig orelse return 0;
    // (loaded with no weapon config: no index, which the C read)
    if (ws.weaponweightindex == null) return 0;
    var bestweight: f32 = 0;
    var bestweapon: c_int = 0;
    for (0..cast(usize, wc.numweapons)) |i| {
        if (wc.weaponinfo[i].valid == 0) continue;
        const index = ws.weaponweightindex[i];
        if (index < 0) continue;
        const weight = c.FuzzyWeight(inventory, wwc, index);
        if (bestweight < weight) {
            bestweight = weight;
            bestweapon = cast(c_int, i);
        }
    }
    return bestweapon;
}

export fn BotResetWeaponState(weaponstate: c_int) void {
    // (the weights are kept; there is nothing else)
    _ = stateFromHandle(weaponstate);
}

export fn BotAllocWeaponState() c_int {
    for (1..c.MAX_CLIENTS + 1) |i| {
        if (botweaponstates[i] == null) {
            botweaponstates[i] = @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(WeaponState))));
            return cast(c_int, i);
        }
    }
    return 0;
}

export fn BotFreeWeaponState(handle: c_int) void {
    if (handle <= 0 or c.MAX_CLIENTS < handle) {
        c.botimport.Print.?(c.PRT_FATAL, str("move state handle %d out of range\n"), handle);
        return;
    }
    const ws = botweaponstates[cast(usize, handle)] orelse {
        c.botimport.Print.?(c.PRT_FATAL, str("invalid move state %d\n"), handle);
        return;
    };
    freeWeaponWeights(handle);
    c.FreeMemory(ws);
    botweaponstates[cast(usize, handle)] = null;
}

export fn BotSetupWeaponAI() c_int {
    const file = c.LibVarString(str("weaponconfig"), str("weapons.c"));
    weaponconfig = loadWeaponConfig(file);
    if (weaponconfig == null) {
        c.botimport.Print.?(c.PRT_FATAL, str("couldn't load the weapon config\n"));
        return c.BLERR_CANNOTLOADWEAPONCONFIG;
    }
    return c.BLERR_NOERROR;
}

export fn BotShutdownWeaponAI() void {
    if (weaponconfig) |wc| c.FreeMemory(wc);
    weaponconfig = null;
    for (1..c.MAX_CLIENTS + 1) |i| {
        if (botweaponstates[i] != null) BotFreeWeaponState(cast(c_int, i));
    }
}
