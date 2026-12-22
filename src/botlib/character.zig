//! The bot library's characters (be_ai_char.c): a bot's characteristics,
//! numbers and strings by index, read for a skill from its character file
//! (and from the default character for what it lacks), kept by file and
//! skill, and between skills interpolated from the two skills around it.
//!
//! Faults of the C, fixed here and in the C (tested in ai_test.zig):
//!  - an index of 80 (one past the last) was taken, and its string never
//!    freed;
//!  - the log's "skill %d" was given a float (what it printed was whatever
//!    was in the register);
//!  - two characters of the same skill interpolated to NaN (0 over 0);
//!  - a string asked for into a buffer of no size was copied without bound.
//! Kept as the C does them: interpolated characters aren't freed, and the
//! file name goes to the log without a line end.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
const toInt = @import("weap.zig").toInt;

const MAX_CHARACTERISTICS = 80;
const CT_INTEGER = 1;
const CT_FLOAT = 2;
const CT_STRING = 3;
const DEFAULT_CHARACTER = "bots/default_c.c";

const Value = extern union {
    integer: c_int,
    _float: f32,
    string: [*c]u8,
};

const Characteristic = extern struct {
    type: u8,
    value: Value,
};

/// as the C's (one characteristic in the struct, the other 80 after it)
const Character = extern struct {
    filename: [c.MAX_QPATH]u8,
    skill: f32,
    c: [MAX_CHARACTERISTICS + 1]Characteristic,
};

var botcharacters: [c.MAX_CLIENTS + 1]?*Character = @splat(null);

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

fn eql(a: [*c]const u8, b: [*c]const u8) bool {
    return c.strcmp(a, b) == 0;
}

fn fromHandle(handle: c_int) ?*Character {
    if (handle <= 0 or c.MAX_CLIENTS < handle) {
        c.botimport.Print.?(c.PRT_FATAL, str("character handle %d out of range\n"), handle);
        return null;
    }
    return botcharacters[cast(usize, handle)] orelse {
        c.botimport.Print.?(c.PRT_FATAL, str("invalid character %d\n"), handle);
        return null;
    };
}

fn dump(ch: *Character) void {
    c.Log_Write(str("%s"), &ch.filename);
    // (the C gave %d the float)
    c.Log_Write(str("skill %d\n"), toInt(ch.skill));
    c.Log_Write(str("{\n"));
    for (ch.c[0..MAX_CHARACTERISTICS], 0..) |x, i| {
        const n: c_int = cast(c_int, i);
        switch (x.type) {
            CT_INTEGER => c.Log_Write(str(" %4d %d\n"), n, x.value.integer),
            CT_FLOAT => c.Log_Write(str(" %4d %f\n"), n, @as(f64, x.value._float)),
            CT_STRING => c.Log_Write(str(" %4d %s\n"), n, x.value.string),
            else => {},
        }
    }
    c.Log_Write(str("}\n"));
}

fn freeStrings(ch: *Character) void {
    for (ch.c[0..MAX_CHARACTERISTICS]) |x| {
        if (x.type == CT_STRING) c.FreeMemory(x.value.string);
    }
}

fn free2(handle: c_int) void {
    if (handle <= 0 or c.MAX_CLIENTS < handle) {
        c.botimport.Print.?(c.PRT_FATAL, str("character handle %d out of range\n"), handle);
        return;
    }
    const ch = botcharacters[cast(usize, handle)] orelse {
        c.botimport.Print.?(c.PRT_FATAL, str("invalid character %d\n"), handle);
        return;
    };
    freeStrings(ch);
    c.FreeMemory(ch);
    botcharacters[cast(usize, handle)] = null;
}

export fn BotFreeCharacter(handle: c_int) void {
    if (c.LibVarGetValue(str("bot_reloadcharacters")) == 0) return;
    free2(handle);
}

fn copy(s: [*c]const u8) [*c]u8 {
    const len = std.mem.len(s);
    const p: [*c]u8 = @ptrCast(c.GetMemory(cast(c_ulong, len + 1)));
    @memcpy(p[0 .. len + 1], s[0 .. len + 1]);
    return p;
}

fn defaults(ch: *Character, defaultch: *Character) void {
    for (ch.c[0..MAX_CHARACTERISTICS], defaultch.c[0..MAX_CHARACTERISTICS]) |*x, d| {
        if (x.type != 0) continue;
        switch (d.type) {
            CT_FLOAT => x.* = .{ .type = CT_FLOAT, .value = .{ ._float = d.value._float } },
            CT_INTEGER => x.* = .{ .type = CT_INTEGER, .value = .{ .integer = d.value.integer } },
            CT_STRING => x.* = .{ .type = CT_STRING, .value = .{ .string = copy(d.value.string) } },
            else => {},
        }
    }
}

fn newCharacter() *Character {
    return @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(Character))));
}

fn discard(source: *c.source_t, ch: *Character) ?*Character {
    c.FreeSource(source);
    freeStrings(ch);
    c.FreeMemory(ch);
    return null;
}

fn loadFromFile(charfile: [*c]u8, skill: c_int) ?*Character {
    var token: c.token_t = undefined;
    var foundcharacter = false;
    c.PC_SetBaseFolder(str(c.BOTFILESBASEFOLDER));
    const source: *c.source_t = c.LoadSourceFile(charfile) orelse {
        c.botimport.Print.?(c.PRT_ERROR, str("counldn't load %s\n"), charfile);
        return null;
    };
    const ch = newCharacter();
    c.Q_strncpyz(&ch.filename, charfile, @sizeOf(@TypeOf(ch.filename)));
    while (c.PC_ReadToken(source, &token) != 0) {
        if (!eql(&token.string, "skill")) {
            c.SourceError(source, str("unknown definition %s\n"), &token.string);
            return discard(source, ch);
        }
        if (c.PC_ExpectTokenType(source, c.TT_NUMBER, 0, &token) == 0) return discard(source, ch);
        if (c.PC_ExpectTokenString(source, str("{")) == 0) return discard(source, ch);
        // (the C compares as unsigned longs)
        if (skill < 0 or token.intvalue == cast(c_ulong, skill)) {
            foundcharacter = true;
            ch.skill = cast(f32, token.intvalue);
            while (c.PC_ExpectAnyToken(source, &token) != 0) {
                if (eql(&token.string, "}")) break;
                if (token.type != c.TT_NUMBER or token.subtype & c.TT_INTEGER == 0) {
                    c.SourceError(source, str("expected integer index, found %s\n"), &token.string);
                    return discard(source, ch);
                }
                const index: c_int = @bitCast(@as(u32, @truncate(token.intvalue)));
                // (the C took MAX_CHARACTERISTICS too)
                if (index < 0 or MAX_CHARACTERISTICS <= index) {
                    c.SourceError(source, str("characteristic index out of range [0, %d]\n"), @as(c_int, MAX_CHARACTERISTICS));
                    return discard(source, ch);
                }
                const x = &ch.c[cast(usize, index)];
                if (x.type != 0) {
                    c.SourceError(source, str("characteristic %d already initialized\n"), index);
                    return discard(source, ch);
                }
                if (c.PC_ExpectAnyToken(source, &token) == 0) return discard(source, ch);
                if (token.type == c.TT_NUMBER) {
                    if (token.subtype & c.TT_FLOAT != 0) {
                        x.value = .{ ._float = cast(f32, token.floatvalue) };
                        x.type = CT_FLOAT;
                    } else {
                        x.value = .{ .integer = @bitCast(@as(u32, @truncate(token.intvalue))) };
                        x.type = CT_INTEGER;
                    }
                } else if (token.type == c.TT_STRING) {
                    c.StripDoubleQuotes(&token.string);
                    x.value = .{ .string = copy(&token.string) };
                    x.type = CT_STRING;
                } else {
                    c.SourceError(source, str("expected integer, float or string, found %s\n"), &token.string);
                    return discard(source, ch);
                }
            }
            break;
        } else {
            var indent: c_int = 1;
            while (indent != 0) {
                if (c.PC_ExpectAnyToken(source, &token) == 0) return discard(source, ch);
                if (eql(&token.string, "{")) {
                    indent += 1;
                } else if (eql(&token.string, "}")) {
                    indent -= 1;
                }
            }
        }
    }
    c.FreeSource(source);
    if (!foundcharacter) {
        freeStrings(ch);
        c.FreeMemory(ch);
        return null;
    }
    return ch;
}

fn findCached(charfile: [*c]const u8, skill: f32) c_int {
    for (1..c.MAX_CLIENTS + 1) |handle| {
        const ch = botcharacters[handle] orelse continue;
        if (eql(&ch.filename, charfile) and (skill < 0 or @abs(@as(f64, ch.skill - skill)) < 0.01)) return cast(c_int, handle);
    }
    return 0;
}

fn loadCached(charfile: [*c]u8, skill: f32, reload: bool) c_int {
    const print = c.botimport.Print.?;
    var handle: usize = 1;
    while (handle <= c.MAX_CLIENTS) : (handle += 1) {
        if (botcharacters[handle] == null) break;
    }
    if (c.MAX_CLIENTS < handle) return 0;
    const dskill: f64 = skill;
    if (!reload) {
        const cachedhandle = findCached(charfile, skill);
        if (cachedhandle != 0) {
            print(c.PRT_MESSAGE, str("loaded cached skill %f from %s\n"), dskill, charfile);
            return cachedhandle;
        }
    }
    const intskill: c_int = cast(c_int, dskill + 0.5);
    if (loadFromFile(charfile, intskill)) |ch| {
        botcharacters[handle] = ch;
        print(c.PRT_MESSAGE, str("loaded skill %d from %s\n"), intskill, charfile);
        return cast(c_int, handle);
    }
    print(c.PRT_WARNING, str("couldn't find skill %d in %s\n"), intskill, charfile);
    if (!reload) {
        const cachedhandle = findCached(DEFAULT_CHARACTER, skill);
        if (cachedhandle != 0) {
            print(c.PRT_MESSAGE, str("loaded cached default skill %d from %s\n"), intskill, charfile);
            return cachedhandle;
        }
    }
    if (loadFromFile(str(DEFAULT_CHARACTER), intskill)) |ch| {
        botcharacters[handle] = ch;
        print(c.PRT_MESSAGE, str("loaded default skill %d from %s\n"), intskill, charfile);
        return cast(c_int, handle);
    }
    if (!reload) {
        const cachedhandle = findCached(charfile, -1);
        if (cachedhandle != 0) {
            print(c.PRT_MESSAGE, str("loaded cached skill %f from %s\n"), @as(f64, botcharacters[cast(usize, cachedhandle)].?.skill), charfile);
            return cachedhandle;
        }
    }
    if (loadFromFile(charfile, -1)) |ch| {
        botcharacters[handle] = ch;
        print(c.PRT_MESSAGE, str("loaded skill %f from %s\n"), @as(f64, ch.skill), charfile);
        return cast(c_int, handle);
    }
    if (!reload) {
        const cachedhandle = findCached(DEFAULT_CHARACTER, -1);
        if (cachedhandle != 0) {
            print(c.PRT_MESSAGE, str("loaded cached default skill %f from %s\n"), @as(f64, botcharacters[cast(usize, cachedhandle)].?.skill), charfile);
            return cachedhandle;
        }
    }
    if (loadFromFile(str(DEFAULT_CHARACTER), -1)) |ch| {
        botcharacters[handle] = ch;
        print(c.PRT_MESSAGE, str("loaded default skill %f from %s\n"), @as(f64, ch.skill), charfile);
        return cast(c_int, handle);
    }
    print(c.PRT_WARNING, str("couldn't load any skill from %s\n"), charfile);
    return 0;
}

fn loadSkill(charfile: [*c]u8, skill: f32) c_int {
    const defaultch = loadCached(str(DEFAULT_CHARACTER), skill, false);
    const ch = loadCached(charfile, skill, toInt(c.LibVarGetValue(str("bot_reloadcharacters"))) != 0);
    if (defaultch != 0 and ch != 0) defaults(botcharacters[cast(usize, ch)].?, botcharacters[cast(usize, defaultch)].?);
    return ch;
}

fn interpolate(handle1: c_int, handle2: c_int, desiredskill: f32) c_int {
    const ch1 = fromHandle(handle1);
    const ch2 = fromHandle(handle2);
    if (ch1 == null or ch2 == null) return 0;
    var handle: usize = 1;
    while (handle <= c.MAX_CLIENTS) : (handle += 1) {
        if (botcharacters[handle] == null) break;
    }
    if (c.MAX_CLIENTS < handle) return 0;
    const out = newCharacter();
    out.skill = desiredskill;
    out.filename = ch1.?.filename;
    botcharacters[handle] = out;
    const a = ch1.?;
    const b = ch2.?;
    // (two of the same skill: the first; the C divided 0 by 0)
    const scale: f32 = if (b.skill == a.skill) 0 else (desiredskill - a.skill) / (b.skill - a.skill);
    for (out.c[0..MAX_CHARACTERISTICS], a.c[0..MAX_CHARACTERISTICS], b.c[0..MAX_CHARACTERISTICS]) |*x, p, q| {
        if (p.type == CT_FLOAT and q.type == CT_FLOAT) {
            x.* = .{ .type = CT_FLOAT, .value = .{ ._float = p.value._float + (q.value._float - p.value._float) * scale } };
        } else if (p.type == CT_INTEGER) {
            x.* = .{ .type = CT_INTEGER, .value = .{ .integer = p.value.integer } };
        } else if (p.type == CT_STRING) {
            x.* = .{ .type = CT_STRING, .value = .{ .string = copy(p.value.string) } };
        }
    }
    return cast(c_int, handle);
}

export fn BotLoadCharacter(charfile: [*c]u8, skill_in: f32) c_int {
    var skill = skill_in;
    if (skill < 1.0) {
        skill = 1.0;
    } else if (5.0 < skill) {
        skill = 5.0;
    }
    // skills 1, 4 and 5 are in the files
    if (skill == 1.0 or skill == 4.0 or skill == 5.0) return loadSkill(charfile, skill);
    var handle = findCached(charfile, skill);
    if (handle != 0) {
        c.botimport.Print.?(c.PRT_MESSAGE, str("loaded cached skill %f from %s\n"), @as(f64, skill), charfile);
        return handle;
    }
    const lo: f32, const hi: f32 = if (skill < 4.0) .{ 1, 4 } else .{ 4, 5 };
    const firstskill = loadSkill(charfile, lo);
    if (firstskill == 0) return 0;
    const secondskill = loadSkill(charfile, hi);
    if (secondskill == 0) return firstskill;
    handle = interpolate(firstskill, secondskill, skill);
    if (handle == 0) return 0;
    dump(botcharacters[cast(usize, handle)].?);
    return handle;
}

fn checkIndex(character: c_int, index: c_int) ?*Characteristic {
    const ch = fromHandle(character) orelse return null;
    if (index < 0 or MAX_CHARACTERISTICS <= index) {
        c.botimport.Print.?(c.PRT_ERROR, str("characteristic %d does not exist\n"), index);
        return null;
    }
    const x = &ch.c[cast(usize, index)];
    if (x.type == 0) {
        c.botimport.Print.?(c.PRT_ERROR, str("characteristic %d is not initialized\n"), index);
        return null;
    }
    return x;
}

export fn Characteristic_Float(character: c_int, index: c_int) f32 {
    _ = fromHandle(character) orelse return 0;
    const x = checkIndex(character, index) orelse return 0;
    return switch (x.type) {
        CT_INTEGER => cast(f32, x.value.integer),
        CT_FLOAT => x.value._float,
        else => {
            c.botimport.Print.?(c.PRT_ERROR, str("characteristic %d is not a float\n"), index);
            return 0;
        },
    };
}

export fn Characteristic_BFloat(character: c_int, index: c_int, min: f32, max: f32) f32 {
    _ = fromHandle(character) orelse return 0;
    if (max < min) {
        c.botimport.Print.?(c.PRT_ERROR, str("cannot bound characteristic %d between %f and %f\n"), index, @as(f64, min), @as(f64, max));
        return 0;
    }
    const value = Characteristic_Float(character, index);
    if (value < min) return min;
    if (max < value) return max;
    return value;
}

export fn Characteristic_Integer(character: c_int, index: c_int) c_int {
    _ = fromHandle(character) orelse return 0;
    const x = checkIndex(character, index) orelse return 0;
    return switch (x.type) {
        CT_INTEGER => x.value.integer,
        CT_FLOAT => toInt(x.value._float),
        else => {
            c.botimport.Print.?(c.PRT_ERROR, str("characteristic %d is not a integer\n"), index);
            return 0;
        },
    };
}

export fn Characteristic_BInteger(character: c_int, index: c_int, min: c_int, max: c_int) c_int {
    _ = fromHandle(character) orelse return 0;
    if (max < min) {
        c.botimport.Print.?(c.PRT_ERROR, str("cannot bound characteristic %d between %d and %d\n"), index, min, max);
        return 0;
    }
    const value = Characteristic_Integer(character, index);
    if (value < min) return min;
    if (max < value) return max;
    return value;
}

export fn Characteristic_String(character: c_int, index: c_int, buf: [*c]u8, size: c_int) void {
    _ = fromHandle(character) orelse return;
    const x = checkIndex(character, index) orelse return;
    if (x.type != CT_STRING) {
        c.botimport.Print.?(c.PRT_ERROR, str("characteristic %d is not a string\n"), index);
        return;
    }
    // (the C copied without bound into a buffer of no size)
    if (size <= 0) return;
    const n: usize = cast(usize, size - 1);
    _ = c.strncpy(buf, x.value.string, n);
    buf[n] = 0;
}

export fn BotShutdownCharacters() void {
    for (1..c.MAX_CLIENTS + 1) |handle| {
        if (botcharacters[handle] != null) free2(cast(c_int, handle));
    }
}
