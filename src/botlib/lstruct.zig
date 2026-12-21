//! The bot library's structures read from and written to scripts
//! (l_struct.c): a structure's fields described by name, offset and type
//! (char, int, float, string of 80, sub structure, arrays of them, bounds),
//! read through the precompiler and written as text.
//!
//! Faults of the C, fixed here and in the C (tested in util_test.zig):
//!  - writing a sub structure wrote the structure it is in instead (with
//!    the sub structure's fields: their offsets read the wrong bytes, past
//!    the structure when it is the smaller).
//!  - a sub structure that failed to read was gone past, and the rest read
//!    as fields.
//!  - a value out of range printed its long numbers as %d.
//! Kept as the C does them: an int field is bounded to 16 bits, the bounds
//! of a bounded char or int are taken through a float, and a float in range
//! is checked as a float.

const std = @import("std");
const c = @import("botlib_c");

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

/// (long) of a float as x86's cvttss2si: past a long (or NaN) it is the
/// least long
fn toLong(f: f32) c_long {
    const lim: f32 = comptime @floatFromInt(@as(i128, 1) << (@bitSizeOf(c_long) - 1));
    if (-lim <= f and f < lim) return @intFromFloat(f);
    return std.math.minInt(c_long);
}

/// (int) of a long, for the %d the C printed it with
fn int(l: c_long) c_int {
    return @truncate(l);
}

export fn FindField(defs: [*c]c.fielddef_t, name: [*c]const u8) ?*c.fielddef_t {
    var i: usize = 0;
    while (defs[i].name != null) : (i += 1) {
        if (c.strcmp(defs[i].name, name) == 0) return &defs[i];
    }
    return null;
}

export fn ReadNumber(source: *c.source_t, fd: *c.fielddef_t, p: ?*anyopaque) c.qboolean {
    var token: c.token_t = undefined;
    var negative = false;
    if (c.PC_ExpectAnyToken(source, &token) == 0) return c.qfalse;
    if (token.type == c.TT_PUNCTUATION) {
        if (fd.type & c.FT_UNSIGNED != 0) {
            c.SourceError(source, str("expected unsigned value, found %s"), &token.string);
            return c.qfalse;
        }
        if (c.strcmp(&token.string, "-") != 0) {
            c.SourceError(source, str("unexpected punctuation %s"), &token.string);
            return c.qfalse;
        }
        negative = true;
        if (c.PC_ExpectAnyToken(source, &token) == 0) return c.qfalse;
    }
    if (token.type != c.TT_NUMBER) {
        c.SourceError(source, str("expected number, found %s"), &token.string);
        return c.qfalse;
    }
    const ftype = fd.type & c.FT_TYPE;
    if (token.subtype & c.TT_FLOAT != 0) {
        if (ftype != c.FT_FLOAT) {
            c.SourceError(source, str("unexpected float"));
            return c.qfalse;
        }
        var floatval: f64 = token.floatvalue;
        if (negative) floatval = -floatval;
        if (fd.type & c.FT_BOUNDED != 0) {
            if (floatval < fd.floatmin or fd.floatmax < floatval) {
                c.SourceError(source, str("float out of range [%f, %f]"), @as(f64, fd.floatmin), @as(f64, fd.floatmax));
                return c.qfalse;
            }
        }
        @as(*align(1) f32, @ptrCast(p)).* = @floatCast(floatval);
        return c.qtrue;
    }
    var intval: c_long = @bitCast(token.intvalue);
    if (negative) intval = -%intval;
    var intmin: c_long = 0;
    var intmax: c_long = 0;
    const unsigned = fd.type & c.FT_UNSIGNED != 0;
    if (ftype == c.FT_CHAR) {
        intmin = if (unsigned) 0 else -128;
        intmax = if (unsigned) 255 else 127;
    }
    if (ftype == c.FT_INT) {
        intmin = if (unsigned) 0 else -32768;
        intmax = if (unsigned) 65535 else 32767;
    }
    if (ftype == c.FT_CHAR or ftype == c.FT_INT) {
        if (fd.type & c.FT_BOUNDED != 0) {
            // Maximum and Minimum of a long and a float: a float
            const lo: f32 = @floatFromInt(intmin);
            const hi: f32 = @floatFromInt(intmax);
            intmin = toLong(if (fd.floatmin < lo) lo else fd.floatmin);
            intmax = toLong(if (hi < fd.floatmax) hi else fd.floatmax);
        }
        if (intval < intmin or intmax < intval) {
            c.SourceError(source, str("value %d out of range [%d, %d]"), int(intval), int(intmin), int(intmax));
            return c.qfalse;
        }
    } else if (ftype == c.FT_FLOAT) {
        if (fd.type & c.FT_BOUNDED != 0) {
            const f: f32 = @floatFromInt(intval);
            if (f < fd.floatmin or fd.floatmax < f) {
                c.SourceError(source, str("value %d out of range [%f, %f]"), int(intval), @as(f64, fd.floatmin), @as(f64, fd.floatmax));
                return c.qfalse;
            }
        }
    }
    if (ftype == c.FT_CHAR) {
        @as(*u8, @ptrCast(p)).* = @truncate(@as(c_ulong, @bitCast(intval)));
    } else if (ftype == c.FT_INT) {
        @as(*align(1) c_uint, @ptrCast(p)).* = @truncate(@as(c_ulong, @bitCast(intval)));
    } else if (ftype == c.FT_FLOAT) {
        @as(*align(1) f32, @ptrCast(p)).* = @floatFromInt(intval);
    }
    return c.qtrue;
}

export fn ReadChar(source: *c.source_t, fd: *c.fielddef_t, p: ?*anyopaque) c.qboolean {
    var token: c.token_t = undefined;
    if (c.PC_ExpectAnyToken(source, &token) == 0) return c.qfalse;
    if (token.type == c.TT_LITERAL) {
        c.StripSingleQuotes(&token.string);
        @as(*u8, @ptrCast(p)).* = token.string[0];
    } else {
        c.PC_UnreadLastToken(source);
        if (ReadNumber(source, fd, p) == 0) return c.qfalse;
    }
    return c.qtrue;
}

export fn ReadString(source: *c.source_t, fd: *c.fielddef_t, p: ?*anyopaque) c_int {
    _ = fd;
    var token: c.token_t = undefined;
    if (c.PC_ExpectTokenType(source, c.TT_STRING, 0, &token) == 0) return 0;
    c.StripDoubleQuotes(&token.string);
    const dst: [*]u8 = @ptrCast(p);
    // strncpy of MAX_STRINGFIELD, then its end
    const len = @min(std.mem.indexOfScalar(u8, &token.string, 0) orelse token.string.len, c.MAX_STRINGFIELD);
    @memcpy(dst[0..len], token.string[0..len]);
    @memset(dst[len..c.MAX_STRINGFIELD], 0);
    dst[c.MAX_STRINGFIELD - 1] = 0;
    return 1;
}

export fn ReadStructure(source: *c.source_t, def: *c.structdef_t, structure: [*c]u8) c_int {
    var token: c.token_t = undefined;
    if (c.PC_ExpectTokenString(source, str("{")) == 0) return 0;
    while (true) {
        if (c.PC_ExpectAnyToken(source, &token) == 0) return c.qfalse;
        if (c.strcmp(&token.string, "}") == 0) break;
        const fd = FindField(def.fields, &token.string) orelse {
            c.SourceError(source, str("unknown structure field %s"), &token.string);
            return c.qfalse;
        };
        const array = fd.type & c.FT_ARRAY != 0;
        var num: c_int = 1;
        if (array) {
            num = fd.maxarray;
            if (c.PC_ExpectTokenString(source, str("{")) == 0) return c.qfalse;
        }
        var p: [*]u8 = structure + @as(usize, @intCast(fd.offset));
        while (0 < num) {
            num -= 1;
            if (array and c.PC_CheckTokenString(source, str("}")) != 0) break;
            switch (fd.type & c.FT_TYPE) {
                c.FT_CHAR => {
                    if (ReadChar(source, fd, p) == 0) return c.qfalse;
                    p += 1;
                },
                c.FT_INT => {
                    if (ReadNumber(source, fd, p) == 0) return c.qfalse;
                    p += @sizeOf(c_int);
                },
                c.FT_FLOAT => {
                    if (ReadNumber(source, fd, p) == 0) return c.qfalse;
                    p += @sizeOf(f32);
                },
                c.FT_STRING => {
                    if (ReadString(source, fd, p) == 0) return c.qfalse;
                    p += c.MAX_STRINGFIELD;
                },
                c.FT_STRUCT => {
                    const sub = fd.substruct;
                    if (sub == null) {
                        c.SourceError(source, str("BUG: no sub structure defined"));
                        return c.qfalse;
                    }
                    if (ReadStructure(source, sub, p) == 0) return c.qfalse;
                    p += @as(usize, @intCast(sub.*.size));
                },
                else => {},
            }
            if (array) {
                if (c.PC_ExpectAnyToken(source, &token) == 0) return c.qfalse;
                if (c.strcmp(&token.string, "}") == 0) break;
                if (c.strcmp(&token.string, ",") != 0) {
                    c.SourceError(source, str("expected a comma, found %s"), &token.string);
                    return c.qfalse;
                }
            }
        }
    }
    return c.qtrue;
}

export fn WriteIndent(fp: *c.FILE, indent: c_int) c_int {
    var n = indent;
    while (0 < n) : (n -= 1) {
        if (c.fprintf(fp, "\t") < 0) return c.qfalse;
    }
    return c.qtrue;
}

export fn WriteFloat(fp: *c.FILE, value: f32) c_int {
    var buf: [128]u8 = undefined;
    _ = c.snprintf(&buf, buf.len, "%f", @as(f64, value));
    var l: usize = std.mem.indexOfScalar(u8, &buf, 0).?;
    // the zeros after the point taken off, and the point with them
    while (1 < l) {
        l -= 1;
        if (buf[l] != '0' and buf[l] != '.') break;
        if (buf[l] == '.') {
            buf[l] = 0;
            break;
        }
        buf[l] = 0;
    }
    if (c.fprintf(fp, "%s", &buf) < 0) return 0;
    return 1;
}

fn writeStructWithIndent(fp: *c.FILE, def: *c.structdef_t, structure: [*c]u8, indent0: c_int) c_int {
    var indent = indent0;
    if (WriteIndent(fp, indent) == 0) return c.qfalse;
    if (c.fprintf(fp, "{\r\n") < 0) return c.qfalse;
    indent += 1;
    var i: usize = 0;
    while (def.fields[i].name != null) : (i += 1) {
        const fd = &def.fields[i];
        if (WriteIndent(fp, indent) == 0) return c.qfalse;
        if (c.fprintf(fp, "%s\t", fd.name) < 0) return c.qfalse;
        var p: [*]u8 = structure + @as(usize, @intCast(fd.offset));
        const array = fd.type & c.FT_ARRAY != 0;
        var num: c_int = 1;
        if (array) {
            num = fd.maxarray;
            if (c.fprintf(fp, "{") < 0) return c.qfalse;
        }
        while (0 < num) {
            num -= 1;
            switch (fd.type & c.FT_TYPE) {
                c.FT_CHAR => {
                    if (c.fprintf(fp, "%d", @as(c_int, @as(i8, @bitCast(p[0])))) < 0) return c.qfalse;
                    p += 1;
                },
                c.FT_INT => {
                    if (c.fprintf(fp, "%d", @as(*align(1) const c_int, @ptrCast(p)).*) < 0) return c.qfalse;
                    p += @sizeOf(c_int);
                },
                c.FT_FLOAT => {
                    if (WriteFloat(fp, @as(*align(1) const f32, @ptrCast(p)).*) == 0) return c.qfalse;
                    p += @sizeOf(f32);
                },
                c.FT_STRING => {
                    if (c.fprintf(fp, "\"%s\"", p) < 0) return c.qfalse;
                    p += c.MAX_STRINGFIELD;
                },
                c.FT_STRUCT => {
                    if (writeStructWithIndent(fp, fd.substruct, p, indent) == 0) return c.qfalse;
                    p += @as(usize, @intCast(fd.substruct.*.size));
                },
                else => {},
            }
            if (array) {
                if (0 < num) {
                    if (c.fprintf(fp, ",") < 0) return c.qfalse;
                } else {
                    if (c.fprintf(fp, "}") < 0) return c.qfalse;
                }
            }
        }
        if (c.fprintf(fp, "\r\n") < 0) return c.qfalse;
    }
    indent -= 1;
    if (WriteIndent(fp, indent) == 0) return c.qfalse;
    if (c.fprintf(fp, "}\r\n") < 0) return c.qfalse;
    return c.qtrue;
}

export fn WriteStructure(fp: *c.FILE, def: *c.structdef_t, structure: [*c]u8) c_int {
    return writeStructWithIndent(fp, def, structure, 0);
}
