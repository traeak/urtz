//! The bot library's variables (l_libvar.c): a list of names with a string
//! and the number read from it.
//!
//! Fault of the C, fixed here and in the C (tested in util_test.zig):
//!  - a string ending in its point ("1.") was read on past its end.
//! Kept as the C does them: only digits and one point are a number (a sign
//! or anything else makes it 0), the one character after the point is taken
//! as a digit whatever it is ("1.x" is 8.2), and the place of a decimal
//! wraps as an int after the tenth.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");

export var libvarlist: ?*c.libvar_t = null;

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

export fn LibVarStringValue(string: [*c]const u8) f32 {
    var dotfound: c_int = 0;
    var value: f32 = 0;
    var s = string;
    while (s[0] != 0) {
        if (s[0] < '0' or '9' < s[0]) {
            if (dotfound != 0 or s[0] != '.') return 0;
            dotfound = 10;
            s += 1;
            if (s[0] == 0) break;
        }
        const d: f32 = cast(f32, @as(c_int, @as(i8, @bitCast(s[0]))) - '0');
        if (dotfound != 0) {
            value = value + d / cast(f32, dotfound);
            dotfound *%= 10;
        } else {
            // (value * 10.0 is a double in the C)
            value = cast(f32, @as(f64, value) * 10.0 + d);
        }
        s += 1;
    }
    return value;
}

fn copy(s: [*c]const u8) [*c]u8 {
    const len = std.mem.len(s);
    const p: [*]u8 = @ptrCast(c.GetMemory(cast(c_ulong, len + 1)));
    @memcpy(p[0 .. len + 1], s[0 .. len + 1]);
    return p;
}

export fn LibVarAlloc(var_name: [*c]const u8) *c.libvar_t {
    const v: *c.libvar_t = @ptrCast(@alignCast(c.GetMemory(@sizeOf(c.libvar_t))));
    v.* = std.mem.zeroes(c.libvar_t);
    v.name = copy(var_name);
    v.next = libvarlist;
    libvarlist = v;
    return v;
}

export fn LibVarDeAlloc(v: *c.libvar_t) void {
    if (v.string != null) c.FreeMemory(v.string);
    c.FreeMemory(v.name);
    c.FreeMemory(v);
}

export fn LibVarDeAllocAll() void {
    while (libvarlist) |v| {
        libvarlist = v.next;
        LibVarDeAlloc(v);
    }
}

export fn LibVarGet(var_name: [*c]const u8) ?*c.libvar_t {
    var v = libvarlist;
    while (v) |x| : (v = x.next) {
        if (c.Q_stricmp(x.name, var_name) == 0) return x;
    }
    return null;
}

export fn LibVarGetString(var_name: [*c]const u8) [*c]u8 {
    const v = LibVarGet(var_name) orelse return str("");
    return v.string;
}

export fn LibVarGetValue(var_name: [*c]const u8) f32 {
    const v = LibVarGet(var_name) orelse return 0;
    return v.value;
}

fn setString(v: *c.libvar_t, value: [*c]const u8) void {
    v.string = copy(value);
    v.value = LibVarStringValue(v.string);
    v.modified = c.qtrue;
}

export fn LibVar(var_name: [*c]const u8, value: [*c]const u8) *c.libvar_t {
    if (LibVarGet(var_name)) |v| return v;
    const v = LibVarAlloc(var_name);
    setString(v, value);
    return v;
}

export fn LibVarString(var_name: [*c]const u8, value: [*c]const u8) [*c]u8 {
    return LibVar(var_name, value).string;
}

export fn LibVarValue(var_name: [*c]const u8, value: [*c]const u8) f32 {
    return LibVar(var_name, value).value;
}

export fn LibVarSet(var_name: [*c]const u8, value: [*c]const u8) void {
    const v = if (LibVarGet(var_name)) |x| blk: {
        c.FreeMemory(x.string);
        break :blk x;
    } else LibVarAlloc(var_name);
    setString(v, value);
}

export fn LibVarChanged(var_name: [*c]const u8) c.qboolean {
    const v = LibVarGet(var_name) orelse return c.qfalse;
    return v.modified;
}

export fn LibVarSetNotModified(var_name: [*c]const u8) void {
    if (LibVarGet(var_name)) |v| v.modified = c.qfalse;
}
