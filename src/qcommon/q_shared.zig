//! Text: names of files, tokens, strings with limits, colours, info strings
//! (\key\value\key\value), and byte order, in Zig (port of
//! code/qcommon/q_shared.c).
//!
//! va, Com_sprintf, COM_ParseError and COM_ParseWarning take printf
//! arguments, so they stay in C (code/qcommon/q_varargs.c).
//!
//! The same as the C, which src/qcommon/q_shared_test.zig compares against.
//! Characters are signed, as on x86: those from 128 up are below a space, so
//! they are white space to the parser.  Strings may be changed in place, and
//! Q_strncpyz fills what is left with zeros.  With these bugs fixed the same
//! way in the C:
//!  - A quote never closed, and SkipRestOfLine on the last line, left the
//!    text's pointer past its end: the next token came from whatever lay
//!    behind it.  They stop at the end now.  SkipRestOfLine also takes a text
//!    that has ended (null), as COM_Parse leaves it.
//!  - Info_SetValueForKey_Big took the old value out with Info_RemoveKey,
//!    which drops out with an error when the string is 1024 or longer, though
//!    these may be 8192: a server with many pk3s couldn't make its
//!    systeminfo.
//!  - Info_SetValueForKey(_Big) with a null value crashed, though it was
//!    meant to take the key out; it does.
//!  - COM_DefaultExtension of an empty name looked in front of it, Com_SkipTokens
//!    behind the end of an empty string, and COM_Compress(NULL) wrote to it.
const std = @import("std");
const cast = @import("cast").cast;

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_sprintf(dest: [*c]u8, size: c_int, fmt: [*:0]const u8, ...) void;
extern fn atof(s: [*c]const u8) f64;

const err_fatal = 0;
const err_drop = 1;
const max_qpath = 64;
const max_token = 1024;
const max_info = 1024;
const big_info = 8192;
const truncate_length = 64;

const S = [*c]u8;
const Cs = [*c]const u8;

fn signed(b: u8) c_int {
    return @as(i8, @bitCast(b));
}

fn span(s: Cs) []const u8 {
    return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(s)), 0);
}

fn lenInt(s: Cs) c_int {
    return cast(c_int, span(s).len);
}

/// Over itself too, if not from before
fn copyDown(dest: S, src: []const u8) void {
    for (src, 0..) |b, i| dest[i] = b;
}

export fn Com_Clamp(min: f32, max: f32, value: f32) f32 {
    if (value < min) return min;
    if (max < value) return max;
    return value;
}

// ---- names of files ------------------------------------------------------

/// After the last /
export fn COM_SkipPath(pathname: S) S {
    var last = pathname;
    var p = pathname;
    while (p[0] != 0) : (p += 1) {
        if (p[0] == '/') last = p + 1;
    }
    return last;
}

export fn COM_GetExtension(name: Cs) Cs {
    if (name == null or name[0] == 0) return "";
    var i = span(name).len - 1;
    while (0 < i and name[i] != '.' and name[i] != '/') i -= 1;
    return if (name[i] == '.') name + i + 1 else "";
}

/// Up to the first . ; may be in place
export fn COM_StripExtension(in: Cs, out: S) void {
    var i: usize = 0;
    while (in[i] != 0 and in[i] != '.') : (i += 1) out[i] = in[i];
    out[i] = 0;
}

/// Puts extension (with its .) after a name that has none
export fn COM_DefaultExtension(path: S, max_size: c_int, extension: Cs) void {
    const name = span(path);
    var i = name.len -| 1;
    while (0 < i and name[i] != '/') : (i -= 1) {
        if (name[i] == '.') return;
    }
    var old: [max_qpath]u8 = undefined;
    Q_strncpyz(&old, path, old.len);
    Com_sprintf(path, max_size, "%s%s", &old, extension);
}

// ---- byte order ----------------------------------------------------------

export fn ShortSwap(l: c_short) c_short {
    return @byteSwap(l);
}

export fn ShortNoSwap(l: c_short) c_short {
    return l;
}

export fn LongSwap(l: c_int) c_int {
    return @byteSwap(l);
}

export fn LongNoSwap(l: c_int) c_int {
    return l;
}

const Qint64 = extern struct { b: [8]u8 };

export fn Long64Swap(ll: Qint64) Qint64 {
    var r = ll;
    std.mem.reverse(u8, &r.b);
    return r;
}

export fn Long64NoSwap(ll: Qint64) Qint64 {
    return ll;
}

export fn FloatSwap(f: *const f32) f32 {
    return @bitCast(@byteSwap(@as(u32, @bitCast(f.*))));
}

export fn FloatNoSwap(f: *const f32) f32 {
    return f.*;
}

// ---- tokens --------------------------------------------------------------

var com_token: [max_token]u8 = @splat(0);
var com_parsename: [max_token]u8 = @splat(0);
var com_lines: c_int = 0;

export fn COM_BeginParseSession(name: Cs) void {
    com_lines = 0;
    Com_sprintf(&com_parsename, com_parsename.len, "%s", name);
}

export fn COM_GetCurrentParseLine() c_int {
    return com_lines;
}

/// For COM_ParseError and COM_ParseWarning
export fn COM_ParseSessionName() Cs {
    return &com_parsename;
}

export fn COM_Parse(data_p: *S) S {
    return COM_ParseExt(data_p, 1);
}

/// To the next character past white space; null at the text's end
fn skipWhitespace(data_: S, new_lines: *bool) S {
    var data = data_;
    while (signed(data[0]) <= ' ') : (data += 1) {
        if (data[0] == 0) return null;
        if (data[0] == '\n') {
            com_lines +%= 1;
            new_lines.* = true;
        }
    }
    return data;
}

/// The next token, "" if there is none: data_p is null then at the text's
/// end; else, without allow_line_breaks, the token is on another line
export fn COM_ParseExt(data_p: *S, allow_line_breaks: c_int) S {
    var new_lines = false;
    var data = data_p.*;
    com_token[0] = 0;
    if (data == null) return &com_token;

    while (true) {
        data = skipWhitespace(data, &new_lines);
        if (data == null) {
            data_p.* = null;
            return &com_token;
        }
        if (new_lines and allow_line_breaks == 0) {
            data_p.* = data;
            return &com_token;
        }
        if (data[0] == '/' and data[1] == '/') {
            data += 2;
            while (data[0] != 0 and data[0] != '\n') data += 1;
        } else if (data[0] == '/' and data[1] == '*') {
            data += 2;
            while (data[0] != 0 and (data[0] != '*' or data[1] != '/')) data += 1;
            if (data[0] != 0) data += 2;
        } else break;
    }

    var len: usize = 0;
    if (data[0] == '"') {
        data += 1;
        while (data[0] != 0 and data[0] != '"') : (data += 1) {
            if (len < max_token - 1) {
                com_token[len] = data[0];
                len += 1;
            }
        }
        // past the quote, but not past the text's end
        if (data[0] != 0) data += 1;
    } else {
        while (true) {
            if (len < max_token - 1) {
                com_token[len] = data[0];
                len += 1;
            }
            data += 1;
            // counted again when it is skipped, as ever
            if (data[0] == '\n') com_lines +%= 1;
            if (signed(data[0]) <= ' ') break;
        }
    }
    com_token[len] = 0;
    data_p.* = data;
    return &com_token;
}

/// Takes the comments out, and leaves one newline or space of any run of
/// white space, in place; the length left
export fn COM_Compress(data_p: S) c_int {
    if (data_p == null) return 0;
    var in = data_p;
    var out = data_p;
    var newline = false;
    var whitespace = false;
    while (in[0] != 0) {
        const c = in[0];
        if (c == '/' and in[1] == '/') {
            while (in[0] != 0 and in[0] != '\n') in += 1;
        } else if (c == '/' and in[1] == '*') {
            while (in[0] != 0 and (in[0] != '*' or in[1] != '/')) in += 1;
            if (in[0] != 0) in += 2;
        } else if (c == '\n' or c == '\r') {
            newline = true;
            in += 1;
        } else if (c == ' ' or c == '\t') {
            whitespace = true;
            in += 1;
        } else {
            if (newline or whitespace) {
                out[0] = if (newline) '\n' else ' ';
                out += 1;
                newline = false;
                whitespace = false;
            }
            out[0] = c;
            out += 1;
            in += 1;
            // in quotes, all of it
            if (c == '"') {
                while (in[0] != 0) {
                    const q = in[0];
                    out[0] = q;
                    out += 1;
                    in += 1;
                    if (q == '"') break;
                }
            }
        }
    }
    out[0] = 0;
    return cast(c_int, @intFromPtr(out) - @intFromPtr(data_p));
}

export fn COM_MatchToken(buf_p: *S, match: Cs) void {
    const token = COM_Parse(buf_p);
    if (!std.mem.eql(u8, span(token), span(match))) Com_Error(err_drop, "MatchToken: %s != %s", token, match);
}

/// The next token should be a {: past the } that closes it
export fn SkipBracedSection(program: *S) void {
    var depth: i32 = 0;
    while (true) {
        const token = COM_ParseExt(program, 1);
        if (token[0] != 0 and token[1] == 0) {
            if (token[0] == '{') depth += 1;
            if (token[0] == '}') depth -= 1;
        }
        if (depth == 0 or program.* == null) return;
    }
}

export fn SkipRestOfLine(data: *S) void {
    if (data.* == null) return;
    var p = data.*;
    while (p[0] != 0) {
        p += 1;
        if ((p - 1)[0] == '\n') {
            com_lines +%= 1;
            break;
        }
    }
    data.* = p;
}

fn count(n: c_int) usize {
    return cast(usize, @max(n, 0));
}

export fn Parse1DMatrix(buf_p: *S, x: c_int, m: [*c]f32) void {
    COM_MatchToken(buf_p, "(");
    for (0..count(x)) |i| m[i] = cast(f32, atof(COM_Parse(buf_p)));
    COM_MatchToken(buf_p, ")");
}

export fn Parse2DMatrix(buf_p: *S, y: c_int, x: c_int, m: [*c]f32) void {
    COM_MatchToken(buf_p, "(");
    for (0..count(y)) |i| Parse1DMatrix(buf_p, x, m + i * count(x));
    COM_MatchToken(buf_p, ")");
}

export fn Parse3DMatrix(buf_p: *S, z: c_int, y: c_int, x: c_int, m: [*c]f32) void {
    COM_MatchToken(buf_p, "(");
    for (0..count(z)) |i| Parse2DMatrix(buf_p, y, x, m + i * count(x) * count(y));
    COM_MatchToken(buf_p, ")");
}

// ---- strings -------------------------------------------------------------

export fn Q_isprint(c: c_int) c_int {
    return @intFromBool(0x20 <= c and c <= 0x7e);
}

export fn Q_islower(c: c_int) c_int {
    return @intFromBool('a' <= c and c <= 'z');
}

export fn Q_isupper(c: c_int) c_int {
    return @intFromBool('A' <= c and c <= 'Z');
}

export fn Q_isalpha(c: c_int) c_int {
    return @intFromBool(('a' <= c and c <= 'z') or ('A' <= c and c <= 'Z'));
}

/// The last c, which may be the 0 at the end
export fn Q_strrchr(string: Cs, c: c_int) S {
    const cc: u8 = @truncate(@as(c_uint, @bitCast(c)));
    const s = span(string);
    const i = if (cc == 0) s.len else std.mem.lastIndexOfScalar(u8, s, cc) orelse return null;
    return @constCast(string + i);
}

/// The nth c
export fn Q_strnchr(string: Cs, c: c_int, n: c_int) S {
    if (string == null) return null;
    var left = n;
    for (span(string), 0..) |b, i| {
        if (signed(b) != c) continue;
        left -%= 1;
        if (left == 0) return @constCast(string + i);
    }
    return null;
}

/// The nth c from the end
export fn Q_strnrchr(string: Cs, c: c_int, n: c_int) S {
    if (string == null) return null;
    var left = n;
    var i = span(string).len;
    while (0 < i) {
        i -= 1;
        if (signed(string[i]) != c) continue;
        left -%= 1;
        if (left == 0) return @constCast(string + i);
    }
    return null;
}

/// Always ends with a 0; what is left of dest is all 0
export fn Q_strncpyz(dest: S, src: Cs, destsize: c_int) void {
    if (dest == null) Com_Error(err_fatal, "Q_strncpyz: NULL dest");
    if (src == null) Com_Error(err_fatal, "Q_strncpyz: NULL src");
    if (destsize < 1) Com_Error(err_fatal, "Q_strncpyz: destsize < 1");
    const size: usize = cast(usize, destsize);
    var i: usize = 0;
    while (i < size - 1 and src[i] != 0) : (i += 1) dest[i] = src[i];
    @memset(dest[i..size], 0);
}

fn upper(b: u8) c_int {
    return signed(std.ascii.toUpper(b));
}

/// Whatever the case, the first n characters: -1, 0 or 1
export fn Q_stricmpn(s1: Cs, s2: Cs, n: c_int) c_int {
    if (s1 == null) return if (s2 == null) 0 else -1;
    if (s2 == null) return 1;
    var left = n;
    var i: usize = 0;
    while (left != 0) : (i += 1) {
        left -%= 1;
        const c1 = upper(s1[i]);
        const c2 = upper(s2[i]);
        if (c1 != c2) return if (c1 < c2) -1 else 1;
        if (c1 == 0) return 0;
    }
    return 0;
}

export fn Q_strncmp(s1: Cs, s2: Cs, n: c_int) c_int {
    var left = n;
    var i: usize = 0;
    while (left != 0) : (i += 1) {
        left -%= 1;
        const c1 = signed(s1[i]);
        const c2 = signed(s2[i]);
        if (c1 != c2) return if (c1 < c2) -1 else 1;
        if (c1 == 0) return 0;
    }
    return 0;
}

export fn Q_stricmp(s1: Cs, s2: Cs) c_int {
    return if (s1 != null and s2 != null) Q_stricmpn(s1, s2, 99999) else -1;
}

fn indexOfIgnoreCase(s: []const u8, find: []const u8) ?usize {
    if (s.len < find.len) return null;
    for (0..s.len - find.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(s[i..][0..find.len], find)) return i;
    }
    return null;
}

/// Whether s2 is in s1; an empty one is in none
export fn Q_strsub(s1: Cs, s2: Cs) c_int {
    if (s1 == null or s2 == null or s2[0] == 0) return 0;
    return @intFromBool(std.mem.indexOf(u8, span(s1), span(s2)) != null);
}

/// The same, whatever the case
export fn Q_strisub(s1: Cs, s2: Cs) c_int {
    if (s1 == null or s2 == null or s2[0] == 0) return 0;
    return @intFromBool(indexOfIgnoreCase(span(s1), span(s2)) != null);
}

export fn Q_strlwr(s1: S) S {
    var s = s1;
    while (s[0] != 0) : (s += 1) s[0] = std.ascii.toLower(s[0]);
    return s1;
}

export fn Q_strupr(s1: S) S {
    var s = s1;
    while (s[0] != 0) : (s += 1) s[0] = std.ascii.toUpper(s[0]);
    return s1;
}

/// Cut to what fits in size
export fn Q_strcat(dest: S, size: c_int, src: Cs) void {
    const l1 = lenInt(dest);
    if (size <= l1) Com_Error(err_fatal, "Q_strcat: already overflowed");
    Q_strncpyz(dest + count(l1), src, size - l1);
}

/// Where find is in s, whatever the case
export fn Q_stristr(s: Cs, find: Cs) Cs {
    const i = indexOfIgnoreCase(span(s), span(find)) orelse return null;
    return s + i;
}

/// ^0 to ^9
fn isColor(p: Cs) bool {
    return p[0] == '^' and '0' <= p[1] and p[1] <= '9';
}

/// The length without the colours
export fn Q_PrintStrlen(string: Cs) c_int {
    if (string == null) return 0;
    var len: c_int = 0;
    var p = string;
    while (p[0] != 0) {
        if (isColor(p)) {
            p += 2;
        } else {
            p += 1;
            len += 1;
        }
    }
    return len;
}

/// For a demo's file name: all but letters and digits become _
export fn Q_CleanDemoStr(string: S) S {
    var s = string;
    while (s[0] != 0) : (s += 1) {
        if (!std.ascii.isAlphanumeric(s[0])) s[0] = '_';
    }
    return string;
}

/// Without the colours, and what doesn't print
export fn Q_CleanStr(string: S) S {
    var s = string;
    var d = string;
    while (s[0] != 0) {
        if (s[0] == '^' and s[1] == '^') {
            s += 1;
        } else if (isColor(s)) {
            s += 2;
        } else {
            if (Q_isprint(s[0]) != 0) {
                d[0] = s[0];
                d += 1;
            }
            s += 1;
        }
    }
    d[0] = 0;
    return string;
}

/// The middle of a long one cut out; buffer holds 64
export fn Com_TruncateLongString(buffer: S, s: Cs) void {
    const length = span(s).len;
    if (length <= truncate_length) return Q_strncpyz(buffer, s, truncate_length);
    Q_strncpyz(buffer, s, truncate_length / 2 - 3);
    Q_strcat(buffer, truncate_length, " ... ");
    Q_strcat(buffer, truncate_length, s + length - truncate_length / 2 + 3);
}

// ---- info strings --------------------------------------------------------

/// The pairs of an info string, one after the other
const Pairs = struct {
    s: []const u8,
    at: usize = 0,

    /// start: its first \, if it has one; end: past its value
    const Pair = struct { key: []const u8, value: []const u8, start: usize, end: usize };

    /// Null past the last, and for a key with no \ after it
    fn next(it: *Pairs) ?Pair {
        const start = it.at;
        const key = if (start < it.s.len and it.s[start] == '\\') start + 1 else start;
        const key_end = std.mem.indexOfScalarPos(u8, it.s, key, '\\') orelse return null;
        const end = std.mem.indexOfScalarPos(u8, it.s, key_end + 1, '\\') orelse it.s.len;
        it.at = end;
        return .{ .key = it.s[key..key_end], .value = it.s[key_end + 1 .. end], .start = start, .end = end };
    }
};

// two, so that one can be compared with the one before
var info_value: [2][big_info]u8 = @splat(@splat(0));
var info_value_index: u1 = 0;

/// The value of a key, in any case; "" if it isn't there.  It stays for one
/// more call.
export fn Info_ValueForKey(s: Cs, key: Cs) Cs {
    if (s == null or key == null) return "";
    const str = span(s);
    if (big_info <= str.len) Com_Error(err_drop, "Info_ValueForKey: oversize infostring");
    const k = span(key);
    var it: Pairs = .{ .s = str };
    while (it.next()) |pair| {
        if (!std.ascii.eqlIgnoreCase(pair.key, k)) continue;
        info_value_index ^= 1;
        const value = &info_value[info_value_index];
        // s may be the other one
        copyDown(value, pair.value);
        value[pair.value.len] = 0;
        return value;
    }
    return "";
}

/// Takes the pair at head, and head past it
export fn Info_NextPair(head: *Cs, key: S, value: S) void {
    var s = head.*;
    if (s[0] == '\\') s += 1;
    key[0] = 0;
    value[0] = 0;

    var o = key;
    while (s[0] != '\\' and s[0] != 0) : (s += 1) {
        o[0] = s[0];
        o += 1;
    }
    o[0] = 0;
    if (s[0] != 0) {
        s += 1;
        o = value;
        while (s[0] != '\\' and s[0] != 0) : (s += 1) {
            o[0] = s[0];
            o += 1;
        }
        o[0] = 0;
    }
    head.* = s;
}

/// The first pair of that key, in that case
fn removeKey(s: S, key: Cs) void {
    const str = span(s);
    const k = span(key);
    if (std.mem.indexOfScalar(u8, k, '\\') != null) return;
    var it: Pairs = .{ .s = str };
    while (it.next()) |pair| {
        if (!std.mem.eql(u8, pair.key, k)) continue;
        const rest = str[pair.end..];
        copyDown(s + pair.start, rest);
        s[pair.start + rest.len] = 0;
        return;
    }
}

export fn Info_RemoveKey(s: S, key: Cs) void {
    if (max_info <= span(s).len) Com_Error(err_drop, "Info_RemoveKey: oversize infostring");
    removeKey(s, key);
}

export fn Info_RemoveKey_Big(s: S, key: Cs) void {
    if (big_info <= span(s).len) Com_Error(err_drop, "Info_RemoveKey_Big: oversize infostring");
    removeKey(s, key);
}

/// Whether it can be an info string.  (The C also meant to look at its
/// length, but never did.)
export fn Info_Validate(s: Cs) c_int {
    var old: u8 = 0;
    var even = true;
    for (span(s)) |b| {
        if (!std.ascii.isPrint(b) or b == ';' or (old == '\\' and b == '"')) return 0;
        if (b == '\\') even = !even;
        old = b;
    }
    return @intFromBool(even);
}

/// In front of the others; without a value the key is taken out.  0, -1 if
/// the key or value can't be, or the length it would have had.
fn setValue(comptime size: usize, s: S, key: Cs, value_: Cs) c_int {
    const value: Cs = if (value_ == null) "" else value_;
    for ("\\;\"") |b| {
        if (std.mem.indexOfScalar(u8, span(key), b) != null or std.mem.indexOfScalar(u8, span(value), b) != null) {
            Com_Printf("WARNING: Can't use keys or values with a '%c': %s = %s\n", @as(c_int, b), key, value);
            return -1;
        }
    }
    removeKey(s, key);
    if (value[0] == 0) return 0;

    var new: [size]u8 = undefined;
    Com_sprintf(&new, new.len, "\\%s\\%s", key, value);
    const n = span(&new).len;
    const old = span(s);
    const length = n + old.len;
    if (size <= length) {
        Com_Printf(if (size == big_info) "WARNING: BIG Info string length exceeded\n" else "WARNING: Info string length exceeded\n");
        return cast(c_int, length);
    }
    @memcpy(new[n..][0 .. old.len + 1], s[0 .. old.len + 1]);
    @memcpy(s[0 .. length + 1], new[0 .. length + 1]);
    return 0;
}

export fn Info_SetValueForKey(s: S, key: Cs, value: Cs) c_int {
    if (max_info <= span(s).len) Com_Error(err_drop, "ERROR: Info_SetValueForKey: oversize infostring");
    return setValue(max_info, s, key, value);
}

export fn Info_SetValueForKey_Big(s: S, key: Cs, value: Cs) c_int {
    if (big_info <= span(s).len) Com_Error(err_drop, "ERROR: Info_SetValueForKey: oversize big infostring");
    return setValue(big_info, s, key, value);
}

// ---- separated text ------------------------------------------------------

fn oneOf(b: u8, set: Cs) bool {
    return std.mem.indexOfScalar(u8, span(set), b) != null;
}

export fn Com_SkipCharset(s: S, sep: Cs) S {
    var p = s;
    if (p == null) return p;
    while (oneOf(p[0], sep)) p += 1;
    return p;
}

/// Past num_tokens tokens and what separates them; s if there are fewer
export fn Com_SkipTokens(s: S, num_tokens: c_int, sep: Cs) S {
    var seps: c_int = 0;
    var p = s;
    while (seps < num_tokens and p[0] != 0) : (p += 1) {
        if (!oneOf(p[0], sep)) continue;
        seps += 1;
        while (oneOf(p[1], sep)) p += 1;
    }
    return if (seps == num_tokens) p else s;
}
