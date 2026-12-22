//! The bot library's fuzzy weights (be_ai_weight.c): a weight is a tree of
//! switches on the bot's inventory, read from a file (the items' and
//! weapons' weights), with a value or a balance (a range) at its leaves.
//! Configs read are kept by file name, unless bot_reloadcharacters is set.
//!
//! Faults of the C, fixed here and in the C (tested in ai_test.zig):
//!  - a file that failed to read left its config (and the name of its last
//!    weight) allocated, unless bot_reloadcharacters was set; a case with an
//!    invalid name left its switch's cases allocated;
//!  - freeing a config went by bot_reloadcharacters as it is now: one read
//!    with it set was lost if it was cleared since, and one read with it
//!    cleared, and kept, was freed if it was set since (and then freed again
//!    from the list);
//!  - interbreeding took the second config's child for the first's, and
//!    raised the minimum of a balance to its weight instead of lowering it;
//!  - a weight number out of range (FindFuzzyWeight's -1) was read before
//!    the weights.
//! Kept as the C does them: a "-" before a value is warned of as set to zero
//! but is dropped (the value is the number after it); an undecided weight
//! takes the decided weight of the next case's switch.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

const MAX_INVENTORYVALUE = 999999;
const MAX_WEIGHT_FILES = 128;

const Sep = c.fuzzyseperator_t;
const Config = c.weightconfig_t;

var weightFileList: [MAX_WEIGHT_FILES]?*Config = @splat(null);

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn eql(a: [*c]const u8, b: [*c]const u8) bool {
    return c.strcmp(a, b) == 0;
}

/// random() of q_shared.h: [0, 1] in a float
pub fn random() f32 {
    return cast(f32, c.rand() & 0x7fff) / @as(f32, 0x7fff);
}

/// crandom() of q_shared.h: a double
pub fn crandom() f64 {
    return 2.0 * (@as(f64, random()) - 0.5);
}

fn intOf(t: *const c.token_t) c_int {
    return @bitCast(@as(u32, @truncate(t.intvalue)));
}

fn readValue(source: *c.source_t, value: *f32) bool {
    var token: c.token_t = undefined;
    if (c.PC_ExpectAnyToken(source, &token) == 0) return false;
    if (eql(&token.string, "-")) {
        c.SourceWarning(source, str("negative value set to zero\n"));
        if (c.PC_ExpectTokenType(source, c.TT_NUMBER, 0, &token) == 0) return false;
    }
    if (token.type != c.TT_NUMBER) {
        c.SourceError(source, str("invalid return value %s\n"), &token.string);
        return false;
    }
    value.* = cast(f32, token.floatvalue);
    return true;
}

fn readFuzzyWeight(source: *c.source_t, fs: *Sep) bool {
    if (c.PC_CheckTokenString(source, str("balance")) != 0) {
        fs.type = c.WT_BALANCE;
        if (c.PC_ExpectTokenString(source, str("(")) == 0) return false;
        if (!readValue(source, &fs.weight)) return false;
        if (c.PC_ExpectTokenString(source, str(",")) == 0) return false;
        if (!readValue(source, &fs.minweight)) return false;
        if (c.PC_ExpectTokenString(source, str(",")) == 0) return false;
        if (!readValue(source, &fs.maxweight)) return false;
        if (c.PC_ExpectTokenString(source, str(")")) == 0) return false;
    } else {
        fs.type = 0;
        if (!readValue(source, &fs.weight)) return false;
        fs.minweight = fs.weight;
        fs.maxweight = fs.weight;
    }
    return c.PC_ExpectTokenString(source, str(";")) != 0;
}

fn freeSeps(fs: ?*Sep) void {
    const s = fs orelse return;
    if (s.child != null) freeSeps(s.child);
    if (s.next != null) freeSeps(s.next);
    c.FreeMemory(s);
}

fn freeConfig2(config: *Config) void {
    for (config.weights[0..cast(usize, config.numweights)]) |w| {
        freeSeps(w.firstseperator);
        if (w.name != null) c.FreeMemory(w.name);
    }
    c.FreeMemory(config);
}

fn cached(config: *Config) bool {
    for (weightFileList) |w| {
        if (w == config) return true;
    }
    return false;
}

/// Frees a config not kept in the list.  (The C went by
/// bot_reloadcharacters as it is now: one read with it set was lost if it
/// was cleared since, and one kept, read with it cleared, was freed if it
/// was set since, then freed again from the list.)
export fn FreeWeightConfig(config: *Config) void {
    if (cached(config)) return;
    freeConfig2(config);
}

fn newSep() *Sep {
    return @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(Sep))));
}

fn readSeps(source: *c.source_t) ?*Sep {
    var token: c.token_t = undefined;
    var founddefault = false;
    var firstfs: ?*Sep = null;
    var lastfs: ?*Sep = null;
    if (c.PC_ExpectTokenString(source, str("(")) == 0) return null;
    if (c.PC_ExpectTokenType(source, c.TT_NUMBER, c.TT_INTEGER, &token) == 0) return null;
    const index = intOf(&token);
    if (index < 0 or c.MAX_WEIGHT_INVENTORY <= index) {
        c.SourceError(source, str("switch index %d out of range\n"), index);
        return null;
    }
    if (c.PC_ExpectTokenString(source, str(")")) == 0) return null;
    if (c.PC_ExpectTokenString(source, str("{")) == 0) return null;
    if (c.PC_ExpectAnyToken(source, &token) == 0) return null;
    while (true) {
        const def = eql(&token.string, "default");
        if (!def and !eql(&token.string, "case")) {
            freeSeps(firstfs);
            c.SourceError(source, str("invalid name %s\n"), &token.string);
            return null;
        }
        const fs = newSep();
        fs.index = index;
        if (lastfs) |l| l.next = fs else firstfs = fs;
        lastfs = fs;
        if (def) {
            if (founddefault) {
                c.SourceError(source, str("switch already has a default\n"));
                freeSeps(firstfs);
                return null;
            }
            fs.value = MAX_INVENTORYVALUE;
            founddefault = true;
        } else {
            if (c.PC_ExpectTokenType(source, c.TT_NUMBER, c.TT_INTEGER, &token) == 0) {
                freeSeps(firstfs);
                return null;
            }
            fs.value = intOf(&token);
        }
        if (c.PC_ExpectTokenString(source, str(":")) == 0 or c.PC_ExpectAnyToken(source, &token) == 0) {
            freeSeps(firstfs);
            return null;
        }
        var newindent = false;
        if (eql(&token.string, "{")) {
            newindent = true;
            if (c.PC_ExpectAnyToken(source, &token) == 0) {
                freeSeps(firstfs);
                return null;
            }
        }
        if (eql(&token.string, "return")) {
            if (!readFuzzyWeight(source, fs)) {
                freeSeps(firstfs);
                return null;
            }
        } else if (eql(&token.string, "switch")) {
            fs.child = readSeps(source);
            if (fs.child == null) {
                freeSeps(firstfs);
                return null;
            }
        } else {
            c.SourceError(source, str("invalid name %s\n"), &token.string);
            // (the C left the cases allocated)
            freeSeps(firstfs);
            return null;
        }
        if (newindent) {
            if (c.PC_ExpectTokenString(source, str("}")) == 0) {
                freeSeps(firstfs);
                return null;
            }
        }
        if (c.PC_ExpectAnyToken(source, &token) == 0) {
            freeSeps(firstfs);
            return null;
        }
        if (eql(&token.string, "}")) break;
    }
    if (!founddefault) {
        c.SourceWarning(source, str("switch without default\n"));
        const fs = newSep();
        fs.index = index;
        fs.value = MAX_INVENTORYVALUE;
        fs.weight = 0;
        if (lastfs) |l| l.next = fs else firstfs = fs;
    }
    return firstfs;
}

/// a config that failed to read, with the name of the weight being read
/// (the C left it allocated, unless bot_reloadcharacters was set)
fn failed(config: *Config, source: *c.source_t, named: bool) ?*Config {
    if (named) config.numweights += 1;
    freeConfig2(config);
    c.FreeSource(source);
    return null;
}

export fn ReadWeightConfig(filename: [*c]u8) ?*Config {
    var avail: usize = 0;
    var token: c.token_t = undefined;
    const keep = c.LibVarGetValue(str("bot_reloadcharacters")) == 0;
    if (keep) {
        var found: ?usize = null;
        for (weightFileList, 0..) |w, n| {
            const config = w orelse {
                if (found == null) found = n;
                continue;
            };
            if (eql(filename, &config.filename)) return config;
        }
        avail = found orelse {
            c.botimport.Print.?(c.PRT_ERROR, str("weightFileList was full trying to load %s\n"), filename);
            return null;
        };
    }
    c.PC_SetBaseFolder(str(c.BOTFILESBASEFOLDER));
    const source: *c.source_t = c.LoadSourceFile(filename) orelse {
        c.botimport.Print.?(c.PRT_ERROR, str("counldn't load %s\n"), filename);
        return null;
    };
    const config: *Config = @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(Config))));
    config.numweights = 0;
    c.Q_strncpyz(&config.filename, filename, @sizeOf(@TypeOf(config.filename)));
    while (c.PC_ReadToken(source, &token) != 0) {
        if (!eql(&token.string, "weight")) {
            c.SourceError(source, str("invalid name %s\n"), &token.string);
            return failed(config, source, false);
        }
        if (c.MAX_WEIGHTS <= config.numweights) {
            c.SourceWarning(source, str("too many fuzzy weights\n"));
            break;
        }
        if (c.PC_ExpectTokenType(source, c.TT_STRING, 0, &token) == 0) return failed(config, source, false);
        c.StripDoubleQuotes(&token.string);
        const w = &config.weights[cast(usize, config.numweights)];
        const len = std.mem.len(@as([*c]u8, &token.string));
        w.name = @ptrCast(c.GetClearedMemory(cast(c_ulong, len + 1)));
        @memcpy(w.name[0 .. len + 1], token.string[0 .. len + 1]);
        if (c.PC_ExpectAnyToken(source, &token) == 0) return failed(config, source, true);
        var newindent = false;
        if (eql(&token.string, "{")) {
            newindent = true;
            if (c.PC_ExpectAnyToken(source, &token) == 0) return failed(config, source, true);
        }
        if (eql(&token.string, "switch")) {
            w.firstseperator = readSeps(source) orelse return failed(config, source, true);
        } else if (eql(&token.string, "return")) {
            const fs = newSep();
            fs.index = 0;
            fs.value = MAX_INVENTORYVALUE;
            if (!readFuzzyWeight(source, fs)) {
                c.FreeMemory(fs);
                return failed(config, source, true);
            }
            w.firstseperator = fs;
        } else {
            c.SourceError(source, str("invalid name %s\n"), &token.string);
            return failed(config, source, true);
        }
        if (newindent) {
            if (c.PC_ExpectTokenString(source, str("}")) == 0) return failed(config, source, true);
        }
        config.numweights += 1;
    }
    c.FreeSource(source);
    c.botimport.Print.?(c.PRT_MESSAGE, str("loaded %s\n"), filename);
    if (c.LibVarGetValue(str("bot_reloadcharacters")) == 0) {
        // (and kept, if it was looked for in the list)
        if (keep) weightFileList[avail] = config;
    }
    return config;
}

export fn FindFuzzyWeight(wc: *Config, name: [*c]u8) c_int {
    for (wc.weights[0..cast(usize, wc.numweights)], 0..) |w, i| {
        if (eql(w.name, name)) return cast(c_int, i);
    }
    return -1;
}

fn between(inventory: [*c]c_int, fs: *Sep) f32 {
    const v = inventory[cast(usize, fs.index)];
    // (an int over an int, as a float; the C is built with -fwrapv)
    const num: f32 = cast(f32, v -% fs.value);
    const den: f32 = cast(f32, fs.next.*.value -% fs.value);
    return num / den;
}

fn fuzzyWeight(inventory: [*c]c_int, fs: *Sep) f32 {
    const v = inventory[cast(usize, fs.index)];
    if (v < fs.value) {
        if (fs.child != null) return fuzzyWeight(inventory, fs.child);
        return fs.weight;
    } else if (fs.next != null) {
        const next: *Sep = fs.next;
        if (v < next.value) {
            const w1 = if (fs.child != null) fuzzyWeight(inventory, fs.child) else fs.weight;
            const w2 = if (next.child != null) fuzzyWeight(inventory, next.child) else next.weight;
            if (next.value == MAX_INVENTORYVALUE) return w2;
            const scale = between(inventory, fs);
            return (1 - scale) * w1 + scale * w2;
        }
        return fuzzyWeight(inventory, next);
    }
    return fs.weight;
}

fn undecided(fs: *Sep) f32 {
    return fs.minweight + random() * (fs.maxweight - fs.minweight);
}

fn fuzzyWeightUndecided(inventory: [*c]c_int, fs: *Sep) f32 {
    const v = inventory[cast(usize, fs.index)];
    if (v < fs.value) {
        if (fs.child != null) return fuzzyWeightUndecided(inventory, fs.child);
        return undecided(fs);
    } else if (fs.next != null) {
        const next: *Sep = fs.next;
        if (v < next.value) {
            const w1 = if (fs.child != null) fuzzyWeightUndecided(inventory, fs.child) else undecided(fs);
            // (the next case's switch decided, as in the C)
            const w2 = if (next.child != null) fuzzyWeight(inventory, next.child) else undecided(next);
            if (next.value == MAX_INVENTORYVALUE) return w2;
            const scale = between(inventory, fs);
            return (1 - scale) * w1 + scale * w2;
        }
        return fuzzyWeightUndecided(inventory, next);
    }
    return fs.weight;
}

/// the weight's first separator, or null for a number out of range (the C
/// read it before or past the weights)
fn first(wc: ?*Config, weightnum: c_int) ?*Sep {
    const w = wc orelse return null;
    if (weightnum < 0 or w.numweights <= weightnum) return null;
    return w.weights[cast(usize, weightnum)].firstseperator;
}

export fn FuzzyWeight(inventory: [*c]c_int, wc: ?*Config, weightnum: c_int) f32 {
    return fuzzyWeight(inventory, first(wc, weightnum) orelse return 0);
}

export fn FuzzyWeightUndecided(inventory: [*c]c_int, wc: ?*Config, weightnum: c_int) f32 {
    return fuzzyWeightUndecided(inventory, first(wc, weightnum) orelse return 0);
}

fn evolve(fs: *Sep) void {
    if (fs.child != null) {
        evolve(fs.child);
    } else if (fs.type == c.WT_BALANCE) {
        // now and then a leap, a mutation (in doubles, as in the C)
        const range: f64 = fs.maxweight - fs.minweight;
        const weight: f64 = fs.weight;
        if (@as(f64, random()) < 0.01) {
            fs.weight = cast(f32, weight + crandom() * range);
        } else {
            fs.weight = cast(f32, weight + crandom() * range * 0.5);
        }
        if (fs.weight < fs.minweight) {
            fs.minweight = fs.weight;
        } else if (fs.maxweight < fs.weight) {
            fs.maxweight = fs.weight;
        }
    }
    if (fs.next != null) evolve(fs.next);
}

export fn EvolveWeightConfig(config: *Config) void {
    for (config.weights[0..cast(usize, config.numweights)]) |w| evolve(w.firstseperator);
}

fn scaleSep(fs: *Sep, scale: f32) void {
    if (fs.child != null) {
        scaleSep(fs.child, scale);
    } else if (fs.type == c.WT_BALANCE) {
        fs.weight = (fs.maxweight + fs.minweight) * scale;
        if (fs.weight < fs.minweight) {
            fs.weight = fs.minweight;
        } else if (fs.maxweight < fs.weight) {
            fs.weight = fs.maxweight;
        }
    }
    if (fs.next != null) scaleSep(fs.next, scale);
}

export fn ScaleWeight(config: *Config, name: [*c]u8, scale_in: f32) void {
    var scale = scale_in;
    if (scale < 0) {
        scale = 0;
    } else if (1 < scale) {
        scale = 1;
    }
    for (config.weights[0..cast(usize, config.numweights)]) |w| {
        if (eql(name, w.name)) {
            scaleSep(w.firstseperator, scale);
            break;
        }
    }
}

fn scaleRange(fs: *Sep, scale: f32) void {
    if (fs.child != null) {
        scaleRange(fs.child, scale);
    } else if (fs.type == c.WT_BALANCE) {
        const mid: f32 = cast(f32, @as(f64, fs.minweight + fs.maxweight) * 0.5);
        fs.maxweight = mid + (fs.maxweight - mid) * scale;
        fs.minweight = mid + (fs.minweight - mid) * scale;
        if (fs.maxweight < fs.minweight) fs.maxweight = fs.minweight;
    }
    if (fs.next != null) scaleRange(fs.next, scale);
}

export fn ScaleFuzzyBalanceRange(config: *Config, scale_in: f32) void {
    var scale = scale_in;
    if (scale < 0) {
        scale = 0;
    } else if (100 < scale) {
        scale = 100;
    }
    for (config.weights[0..cast(usize, config.numweights)]) |w| scaleRange(w.firstseperator, scale);
}

fn interbreed(fs1: *Sep, fs2: *Sep, fsout: *Sep) bool {
    if (fs1.child != null) {
        if (fs2.child == null or fsout.child == null) {
            c.botimport.Print.?(c.PRT_ERROR, str("cannot interbreed weight configs, unequal child\n"));
            return false;
        }
        // (the C took the second's child for the first's)
        if (!interbreed(fs1.child, fs2.child, fsout.child)) return false;
    } else if (fs1.type == c.WT_BALANCE) {
        if (fs2.type != c.WT_BALANCE or fsout.type != c.WT_BALANCE) {
            c.botimport.Print.?(c.PRT_ERROR, str("cannot interbreed weight configs, unequal balance\n"));
            return false;
        }
        fsout.weight = (fs1.weight + fs2.weight) / 2;
        if (fsout.maxweight < fsout.weight) fsout.maxweight = fsout.weight;
        // (the C raised the minimum to the weight)
        if (fsout.weight < fsout.minweight) fsout.minweight = fsout.weight;
    }
    if (fs1.next != null) {
        if (fs2.next == null or fsout.next == null) {
            c.botimport.Print.?(c.PRT_ERROR, str("cannot interbreed weight configs, unequal next\n"));
            return false;
        }
        if (!interbreed(fs1.next, fs2.next, fsout.next)) return false;
    }
    return true;
}

export fn InterbreedWeightConfigs(config1: *Config, config2: *Config, configout: *Config) void {
    if (config1.numweights != config2.numweights or config1.numweights != configout.numweights) {
        c.botimport.Print.?(c.PRT_ERROR, str("cannot interbreed weight configs, unequal numweights\n"));
        return;
    }
    for (0..cast(usize, config1.numweights)) |i| {
        _ = interbreed(config1.weights[i].firstseperator, config2.weights[i].firstseperator, configout.weights[i].firstseperator);
    }
}

export fn BotShutdownWeights() void {
    for (&weightFileList) |*w| {
        if (w.*) |config| {
            freeConfig2(config);
            w.* = null;
        }
    }
}
