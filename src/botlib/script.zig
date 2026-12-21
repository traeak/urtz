//! The bot library's lexer (was code/botlib/l_script.c): C-like tokens from a
//! script in memory or a file, for the precompiler (precomp.zig), the bot
//! library's C, and through it the UI's and cgame's menu and HUD scripts.
//!
//! Faults of the C fixed here and in it (it stays in the tree as the reference
//! of src/botlib/parse_test.zig):
//!  - the error and warning texts could overflow their 1024 bytes (in
//!    l_varargs.c now, which formats them);
//!  - an expected number of the wrong kind put its kind's name after whatever
//!    was in an uninitialized buffer, and a wrong punctuation passed a
//!    structure where its text was wanted;
//!  - an escape \x or \ddd with many digits overflowed an int;
//!  - "1." read past its string (and was worth -3.8); a number too big for an
//!    unsigned long converted to one;
//!  - quotes were stripped from an empty string by looking before it;
//!  - the base folder was a printf format and a script's name was copied
//!    without a bound;
//!  - PS_NextWhiteSpaceChar went on past the script's end after a read that
//!    ended there;
//!  - in primitive mode a ; gave an empty token and stayed put, so skipping
//!    to a string never ended (nothing turns that mode on).
//! What it does with a char of 128 or more is what x86's signed char gives
//! everywhere (white space outside strings), also where char is unsigned.
const std = @import("std");
const c = @import("botlib_c");

const MAX_TOKEN: usize = c.MAX_TOKEN;

/// The script's char as C's signed char on x86
fn sch(ch: u8) i8 {
    return @bitCast(ch);
}

fn str(s: [*c]const u8) []const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(s)));
}

fn same(a: [*c]const u8, b: [*c]const u8) bool {
    return std.mem.eql(u8, str(a), str(b));
}

/// The unsigned long C converts a double to, where it can
pub fn ulongOf(f: f64) c_ulong {
    if (std.math.isNan(f)) return 0;
    const top: f64 = comptime @floatFromInt(@as(u128, std.math.maxInt(c_ulong)) + 1);
    if (top <= f) return std.math.maxInt(c_ulong);
    if (f < 0) {
        const bottom: f64 = comptime @floatFromInt(std.math.minInt(c_long));
        if (f <= bottom) return @bitCast(@as(c_long, std.math.minInt(c_long)));
        return @bitCast(@as(c_long, @intFromFloat(f)));
    }
    return @intFromFloat(f);
}

/// A block of the bot library's memory as a T.  The blocks are aligned as an
/// unsigned long, which is 4 bytes on Windows, where the C (as on x86 at all)
/// doesn't mind it either.
pub fn memory(comptime T: type, block: ?*anyopaque) *T {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(block.?));
}

fn P(s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}

/// Longer ones first
var default_punctuations = [_]c.punctuation_t{
    .{ .p = P(">>="), .n = c.P_RSHIFT_ASSIGN, .next = null },
    .{ .p = P("<<="), .n = c.P_LSHIFT_ASSIGN, .next = null },
    .{ .p = P("..."), .n = c.P_PARMS, .next = null },
    .{ .p = P("##"), .n = c.P_PRECOMPMERGE, .next = null },
    .{ .p = P("&&"), .n = c.P_LOGIC_AND, .next = null },
    .{ .p = P("||"), .n = c.P_LOGIC_OR, .next = null },
    .{ .p = P(">="), .n = c.P_LOGIC_GEQ, .next = null },
    .{ .p = P("<="), .n = c.P_LOGIC_LEQ, .next = null },
    .{ .p = P("=="), .n = c.P_LOGIC_EQ, .next = null },
    .{ .p = P("!="), .n = c.P_LOGIC_UNEQ, .next = null },
    .{ .p = P("*="), .n = c.P_MUL_ASSIGN, .next = null },
    .{ .p = P("/="), .n = c.P_DIV_ASSIGN, .next = null },
    .{ .p = P("%="), .n = c.P_MOD_ASSIGN, .next = null },
    .{ .p = P("+="), .n = c.P_ADD_ASSIGN, .next = null },
    .{ .p = P("-="), .n = c.P_SUB_ASSIGN, .next = null },
    .{ .p = P("++"), .n = c.P_INC, .next = null },
    .{ .p = P("--"), .n = c.P_DEC, .next = null },
    .{ .p = P("&="), .n = c.P_BIN_AND_ASSIGN, .next = null },
    .{ .p = P("|="), .n = c.P_BIN_OR_ASSIGN, .next = null },
    .{ .p = P("^="), .n = c.P_BIN_XOR_ASSIGN, .next = null },
    .{ .p = P(">>"), .n = c.P_RSHIFT, .next = null },
    .{ .p = P("<<"), .n = c.P_LSHIFT, .next = null },
    .{ .p = P("->"), .n = c.P_POINTERREF, .next = null },
    .{ .p = P("::"), .n = c.P_CPP1, .next = null },
    .{ .p = P(".*"), .n = c.P_CPP2, .next = null },
    .{ .p = P("*"), .n = c.P_MUL, .next = null },
    .{ .p = P("/"), .n = c.P_DIV, .next = null },
    .{ .p = P("%"), .n = c.P_MOD, .next = null },
    .{ .p = P("+"), .n = c.P_ADD, .next = null },
    .{ .p = P("-"), .n = c.P_SUB, .next = null },
    .{ .p = P("="), .n = c.P_ASSIGN, .next = null },
    .{ .p = P("&"), .n = c.P_BIN_AND, .next = null },
    .{ .p = P("|"), .n = c.P_BIN_OR, .next = null },
    .{ .p = P("^"), .n = c.P_BIN_XOR, .next = null },
    .{ .p = P("~"), .n = c.P_BIN_NOT, .next = null },
    .{ .p = P("!"), .n = c.P_LOGIC_NOT, .next = null },
    .{ .p = P(">"), .n = c.P_LOGIC_GREATER, .next = null },
    .{ .p = P("<"), .n = c.P_LOGIC_LESS, .next = null },
    .{ .p = P("."), .n = c.P_REF, .next = null },
    .{ .p = P(","), .n = c.P_COMMA, .next = null },
    .{ .p = P(";"), .n = c.P_SEMICOLON, .next = null },
    .{ .p = P(":"), .n = c.P_COLON, .next = null },
    .{ .p = P("?"), .n = c.P_QUESTIONMARK, .next = null },
    .{ .p = P("("), .n = c.P_PARENTHESESOPEN, .next = null },
    .{ .p = P(")"), .n = c.P_PARENTHESESCLOSE, .next = null },
    .{ .p = P("{"), .n = c.P_BRACEOPEN, .next = null },
    .{ .p = P("}"), .n = c.P_BRACECLOSE, .next = null },
    .{ .p = P("["), .n = c.P_SQBRACKETOPEN, .next = null },
    .{ .p = P("]"), .n = c.P_SQBRACKETCLOSE, .next = null },
    .{ .p = P("\\"), .n = c.P_BACKSLASH, .next = null },
    .{ .p = P("#"), .n = c.P_PRECOMP, .next = null },
    .{ .p = P("$"), .n = c.P_DOLLAR, .next = null },
    .{ .p = null, .n = 0, .next = null },
};

/// Where LoadScriptFile looks
var basefolder: [c.MAX_QPATH]u8 = @splat(0);

/// For each first char, the punctuations that start with it, longer first.
/// (They are linked through the table given, which they all share.)
fn createPunctuationTable(script: *c.script_t, punctuations: [*c]c.punctuation_t) void {
    const size = 256 * @sizeOf([*c]c.punctuation_t);
    if (script.punctuationtable == null) script.punctuationtable = memory([*c]c.punctuation_t, c.GetMemory(size));
    const table = script.punctuationtable[0..256];
    @memset(table, null);
    var i: usize = 0;
    while (punctuations[i].p != null) : (i += 1) {
        const newp = &punctuations[i];
        const first = newp.p[0];
        var lastp: [*c]c.punctuation_t = null;
        var p = table[first];
        while (p != null) : (p = p.*.next) {
            if (str(p.*.p).len < str(newp.p).len) {
                newp.next = p;
                if (lastp != null) lastp.*.next = newp else table[first] = newp;
                break;
            }
            lastp = p;
        }
        if (p == null) {
            newp.next = null;
            if (lastp != null) lastp.*.next = newp else table[first] = newp;
        }
    }
}

export fn PunctuationFromNum(script: *c.script_t, num: c_int) [*c]const u8 {
    var i: usize = 0;
    while (script.punctuations[i].p != null) : (i += 1) {
        if (script.punctuations[i].n == num) return script.punctuations[i].p;
    }
    return "unkown punctuation";
}

export fn SetScriptPunctuations(script: *c.script_t, p: [*c]c.punctuation_t) void {
    const table: [*c]c.punctuation_t = if (p != null) p else &default_punctuations;
    createPunctuationTable(script, table);
    script.punctuations = table;
}

/// Spaces, tabs, // and /* */ comments; counts the lines.  False at the end.
fn readWhiteSpace(s: *c.script_t) bool {
    while (true) {
        while (sch(s.script_p[0]) <= ' ') {
            if (s.script_p[0] == 0) return false;
            if (s.script_p[0] == '\n') s.line += 1;
            s.script_p += 1;
        }
        if (s.script_p[0] == '/') {
            if (s.script_p[1] == '/') {
                s.script_p += 1;
                while (true) {
                    s.script_p += 1;
                    if (s.script_p[0] == 0) return false;
                    if (s.script_p[0] == '\n') break;
                }
                s.line += 1;
                s.script_p += 1;
                if (s.script_p[0] == 0) return false;
                continue;
            } else if (s.script_p[1] == '*') {
                s.script_p += 1;
                while (true) {
                    s.script_p += 1;
                    if (s.script_p[0] == 0) return false;
                    if (s.script_p[0] == '\n') s.line += 1;
                    if (s.script_p[0] == '*' and s.script_p[1] == '/') break;
                }
                s.script_p += 1;
                if (s.script_p[0] == 0) return false;
                s.script_p += 1;
                if (s.script_p[0] == 0) return false;
                continue;
            }
        }
        return true;
    }
}

/// The char after a backslash; \ddd is decimal, not octal
fn readEscapeCharacter(s: *c.script_t, ch: *u8) bool {
    s.script_p += 1;
    var value: i32 = switch (s.script_p[0]) {
        '\\' => '\\',
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 0x0b,
        'b' => 0x08,
        'f' => 0x0c,
        'a' => 0x07,
        '\'' => '\'',
        '"' => '"',
        '?' => '?',
        'x' => hex: {
            s.script_p += 1;
            var val: i32 = 0;
            while (true) : (s.script_p += 1) {
                var d: i32 = sch(s.script_p[0]);
                if ('0' <= d and d <= '9') {
                    d -= '0';
                } else if ('A' <= d and d <= 'Z') {
                    d = d - 'A' + 10;
                } else if ('a' <= d and d <= 'z') {
                    d = d - 'a' + 10;
                } else break;
                if (val <= 0xFF) val = val * 16 + d;
            }
            s.script_p -= 1;
            break :hex val;
        },
        else => dec: {
            const first = sch(s.script_p[0]);
            if (first < '0' or '9' < first) c.ScriptError(s, @constCast("unknown escape char"));
            var val: i32 = 0;
            while (true) : (s.script_p += 1) {
                const d: i32 = sch(s.script_p[0]);
                if (d < '0' or '9' < d) break;
                if (val <= 0xFF) val = val * 10 + d - '0';
            }
            s.script_p -= 1;
            break :dec val;
        },
    };
    if (0xFF < value) {
        c.ScriptWarning(s, @constCast("too large value in escape character"));
        value = 0xFF;
    }
    s.script_p += 1;
    ch.* = @truncate(@as(u32, @bitCast(value)));
    return true;
}

/// A string in quote (" or '), escapes read, quotes kept; strings with only
/// white space between them are one
fn readString(s: *c.script_t, token: *c.token_t, quote: u8) bool {
    token.type = if (quote == '"') c.TT_STRING else c.TT_LITERAL;
    var len: usize = 0;
    token.string[len] = s.script_p[0];
    len += 1;
    s.script_p += 1;
    while (true) {
        // room for the quote and the zero
        if (MAX_TOKEN - 2 <= len) {
            c.ScriptError(s, @constCast("string longer than MAX_TOKEN = %d"), @as(c_int, MAX_TOKEN));
            return false;
        }
        if (s.script_p[0] == '\\' and s.flags & c.SCFL_NOSTRINGESCAPECHARS == 0) {
            if (!readEscapeCharacter(s, &token.string[len])) {
                token.string[len] = 0;
                return false;
            }
            len += 1;
        } else if (s.script_p[0] == quote) {
            s.script_p += 1;
            if (s.flags & c.SCFL_NOSTRINGWHITESPACES != 0) break;
            const back = s.script_p;
            const line = s.line;
            if (!readWhiteSpace(s) or s.script_p[0] != quote) {
                s.script_p = back;
                s.line = line;
                break;
            }
            s.script_p += 1;
        } else {
            if (s.script_p[0] == 0) {
                token.string[len] = 0;
                c.ScriptError(s, @constCast("missing trailing quote"));
                return false;
            }
            if (s.script_p[0] == '\n') {
                token.string[len] = 0;
                c.ScriptError(s, @constCast("newline inside string %s"), @as([*c]u8, &token.string));
                return false;
            }
            token.string[len] = s.script_p[0];
            len += 1;
            s.script_p += 1;
        }
    }
    token.string[len] = quote;
    len += 1;
    token.string[len] = 0;
    token.subtype = @intCast(len);
    return true;
}

fn isNameChar(ch: u8) bool {
    return ('a' <= ch and ch <= 'z') or ('A' <= ch and ch <= 'Z') or ('0' <= ch and ch <= '9') or ch == '_';
}

fn readName(s: *c.script_t, token: *c.token_t) bool {
    token.type = c.TT_NAME;
    var len: usize = 0;
    while (true) {
        token.string[len] = s.script_p[0];
        len += 1;
        s.script_p += 1;
        if (MAX_TOKEN <= len) {
            c.ScriptError(s, @constCast("name longer than MAX_TOKEN = %d"), @as(c_int, MAX_TOKEN));
            return false;
        }
        if (!isNameChar(s.script_p[0])) break;
    }
    token.string[len] = 0;
    token.subtype = @intCast(len);
    return true;
}

/// The value of a number token's text
pub fn numberValue(string: [*c]const u8, subtype: c_int, intvalue: *c_ulong, floatvalue: *f64) void {
    var s = string;
    intvalue.* = 0;
    floatvalue.* = 0;
    if (subtype & c.TT_FLOAT != 0) {
        var dotfound: c_ulong = 0;
        while (s[0] != 0) {
            if (s[0] == '.') {
                if (dotfound != 0) return;
                dotfound = 10;
                s += 1;
                if (s[0] == 0) break;
            }
            const d: f64 = @floatFromInt(@as(i32, sch(s[0])) - '0');
            if (dotfound != 0) {
                floatvalue.* = floatvalue.* + d / @as(f64, @floatFromInt(dotfound));
                dotfound *%= 10;
            } else {
                floatvalue.* = floatvalue.* * 10.0 + d;
            }
            s += 1;
        }
        intvalue.* = ulongOf(floatvalue.*);
    } else if (subtype & c.TT_DECIMAL != 0) {
        while (s[0] != 0) : (s += 1) intvalue.* = intvalue.* *% 10 +% digit(s[0]);
        floatvalue.* = @floatFromInt(intvalue.*);
    } else if (subtype & c.TT_HEX != 0) {
        s += 2;
        while (s[0] != 0) : (s += 1) {
            intvalue.* <<= 4;
            const ch = s[0];
            const d: c_ulong = if ('a' <= ch and ch <= 'f') ch - 'a' + 10 else if ('A' <= ch and ch <= 'F') ch - 'A' + 10 else digit(ch);
            intvalue.* +%= d;
        }
        floatvalue.* = @floatFromInt(intvalue.*);
    } else if (subtype & c.TT_OCTAL != 0) {
        s += 1;
        while (s[0] != 0) : (s += 1) intvalue.* = (intvalue.* << 3) +% digit(s[0]);
        floatvalue.* = @floatFromInt(intvalue.*);
    } else if (subtype & c.TT_BINARY != 0) {
        s += 2;
        while (s[0] != 0) : (s += 1) intvalue.* = (intvalue.* << 1) +% digit(s[0]);
        floatvalue.* = @floatFromInt(intvalue.*);
    }
}

/// (ch - '0') as C adds it to an unsigned long
fn digit(ch: u8) c_ulong {
    return @bitCast(@as(c_long, @as(i32, sch(ch)) - '0'));
}

fn readNumber(s: *c.script_t, token: *c.token_t) bool {
    token.type = c.TT_NUMBER;
    var len: usize = 0;
    const p = s.script_p;
    if (p[0] == '0' and (p[1] == 'x' or p[1] == 'X')) {
        token.string[0] = p[0];
        token.string[1] = p[1];
        len = 2;
        s.script_p += 2;
        var ch = s.script_p[0];
        // (A is the only capital letter it takes)
        while (('0' <= ch and ch <= '9') or ('a' <= ch and ch <= 'f') or ch == 'A') {
            token.string[len] = ch;
            len += 1;
            s.script_p += 1;
            if (MAX_TOKEN <= len) {
                c.ScriptError(s, @constCast("hexadecimal number longer than MAX_TOKEN = %d"), @as(c_int, MAX_TOKEN));
                return false;
            }
            ch = s.script_p[0];
        }
        token.subtype |= c.TT_HEX;
    } else if (p[0] == '0' and (p[1] == 'b' or p[1] == 'B')) {
        token.string[0] = p[0];
        token.string[1] = p[1];
        len = 2;
        s.script_p += 2;
        var ch = s.script_p[0];
        while (ch == '0' or ch == '1') {
            token.string[len] = ch;
            len += 1;
            s.script_p += 1;
            if (MAX_TOKEN <= len) {
                c.ScriptError(s, @constCast("binary number longer than MAX_TOKEN = %d"), @as(c_int, MAX_TOKEN));
                return false;
            }
            ch = s.script_p[0];
        }
        token.subtype |= c.TT_BINARY;
    } else {
        var octal = p[0] == '0';
        var dot = false;
        while (true) {
            const ch = s.script_p[0];
            if (ch == '.') {
                dot = true;
            } else if (ch == '8' or ch == '9') {
                octal = false;
            } else if (sch(ch) < '0' or '9' < sch(ch)) break;
            token.string[len] = ch;
            len += 1;
            s.script_p += 1;
            if (MAX_TOKEN - 1 <= len) {
                c.ScriptError(s, @constCast("number longer than MAX_TOKEN = %d"), @as(c_int, MAX_TOKEN));
                return false;
            }
        }
        token.subtype |= if (octal) c.TT_OCTAL else c.TT_DECIMAL;
        if (dot) token.subtype |= c.TT_FLOAT;
    }
    for (0..2) |_| {
        const ch = s.script_p[0];
        if ((ch == 'l' or ch == 'L') and token.subtype & c.TT_LONG == 0) {
            s.script_p += 1;
            token.subtype |= c.TT_LONG;
        } else if ((ch == 'u' or ch == 'U') and token.subtype & (c.TT_UNSIGNED | c.TT_FLOAT) == 0) {
            s.script_p += 1;
            token.subtype |= c.TT_UNSIGNED;
        }
    }
    token.string[len] = 0;
    numberValue(&token.string, token.subtype, &token.intvalue, &token.floatvalue);
    if (token.subtype & c.TT_FLOAT == 0) token.subtype |= c.TT_INTEGER;
    return true;
}

fn readPunctuation(s: *c.script_t, token: *c.token_t) bool {
    var punc = s.punctuationtable[s.script_p[0]];
    while (punc != null) : (punc = punc.*.next) {
        const p = str(punc.*.p);
        if (@intFromPtr(s.script_p) + p.len <= @intFromPtr(s.end_p) and std.mem.eql(u8, s.script_p[0..p.len], p)) {
            @memset(&token.string, 0);
            @memcpy(token.string[0..p.len], p);
            s.script_p += p.len;
            token.type = c.TT_PUNCTUATION;
            token.subtype = punc.*.n;
            return true;
        }
    }
    return false;
}

/// Anything up to white space or a ;
fn readPrimitive(s: *c.script_t, token: *c.token_t) bool {
    var len: usize = 0;
    while (' ' < sch(s.script_p[0]) and s.script_p[0] != ';') {
        if (MAX_TOKEN <= len) {
            c.ScriptError(s, @constCast("primitive token longer than MAX_TOKEN = %d"), @as(c_int, MAX_TOKEN));
            return false;
        }
        token.string[len] = s.script_p[0];
        len += 1;
        s.script_p += 1;
    }
    // A ; alone is a token of its own (the C gave an empty one and stayed
    // there, so reading on for something never ended)
    if (len == 0 and s.script_p[0] == ';') {
        token.string[0] = ';';
        len = 1;
        s.script_p += 1;
    }
    // (C's zero for a token of MAX_TOKEN chars went to the type, which is 0)
    if (len < MAX_TOKEN) token.string[len] = 0;
    s.token = token.*;
    return true;
}

export fn PS_ReadToken(script: *c.script_t, token: *c.token_t) c_int {
    const s = script;
    if (s.tokenavailable != 0) {
        s.tokenavailable = 0;
        token.* = s.token;
        return 1;
    }
    s.lastscript_p = s.script_p;
    s.lastline = s.line;
    token.* = std.mem.zeroes(c.token_t);
    s.whitespace_p = s.script_p;
    token.whitespace_p = s.script_p;
    if (!readWhiteSpace(s)) return 0;
    s.endwhitespace_p = s.script_p;
    token.endwhitespace_p = s.script_p;
    token.line = s.line;
    token.linescrossed = s.line - s.lastline;
    const ch = s.script_p[0];
    if (ch == '"') {
        if (!readString(s, token, '"')) return 0;
    } else if (ch == '\'') {
        if (!readString(s, token, '\'')) return 0;
    } else if (('0' <= ch and ch <= '9') or (ch == '.' and '0' <= s.script_p[1] and s.script_p[1] <= '9')) {
        if (!readNumber(s, token)) return 0;
    } else if (s.flags & c.SCFL_PRIMITIVE != 0) {
        return @intFromBool(readPrimitive(s, token));
    } else if (('a' <= ch and ch <= 'z') or ('A' <= ch and ch <= 'Z') or ch == '_') {
        if (!readName(s, token)) return 0;
    } else if (!readPunctuation(s, token)) {
        c.ScriptError(s, @constCast("can't read token"));
        return 0;
    }
    s.token = token.*;
    return 1;
}

export fn PS_ExpectTokenString(script: *c.script_t, string: [*c]u8) c_int {
    var token: c.token_t = undefined;
    if (PS_ReadToken(script, &token) == 0) {
        c.ScriptError(script, @constCast("couldn't find expected %s"), string);
        return 0;
    }
    if (!same(&token.string, string)) {
        c.ScriptError(script, @constCast("expected %s, found %s"), string, @as([*c]u8, &token.string));
        return 0;
    }
    return 1;
}

/// The name of a kind of token, "" if it has none
pub fn typeName(t: c_int) [*:0]const u8 {
    return switch (t) {
        c.TT_STRING => "string",
        c.TT_LITERAL => "literal",
        c.TT_NUMBER => "number",
        c.TT_NAME => "name",
        c.TT_PUNCTUATION => "punctuation",
        else => "",
    };
}

/// The name of a kind of number ("hex long", " unsigned")
pub fn numberKindName(subtype: c_int, buf: *[64]u8) [*:0]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var base: []const u8 = "";
    if (subtype & c.TT_DECIMAL != 0) base = "decimal";
    if (subtype & c.TT_HEX != 0) base = "hex";
    if (subtype & c.TT_OCTAL != 0) base = "octal";
    if (subtype & c.TT_BINARY != 0) base = "binary";
    w.writeAll(base) catch {};
    if (subtype & c.TT_LONG != 0) w.writeAll(" long") catch {};
    if (subtype & c.TT_UNSIGNED != 0) w.writeAll(" unsigned") catch {};
    if (subtype & c.TT_FLOAT != 0) w.writeAll(" float") catch {};
    if (subtype & c.TT_INTEGER != 0) w.writeAll(" integer") catch {};
    w.writeByte(0) catch {};
    return @ptrCast(buf);
}

export fn PS_ExpectTokenType(script: *c.script_t, @"type": c_int, subtype: c_int, token: *c.token_t) c_int {
    if (PS_ReadToken(script, token) == 0) {
        c.ScriptError(script, @constCast("couldn't read expected token"));
        return 0;
    }
    if (token.type != @"type") {
        c.ScriptError(script, @constCast("expected a %s, found %s"), typeName(@"type"), @as([*c]u8, &token.string));
        return 0;
    }
    if (token.type == c.TT_NUMBER) {
        if (token.subtype & subtype != subtype) {
            var buf: [64]u8 = undefined;
            c.ScriptError(script, @constCast("expected %s, found %s"), numberKindName(subtype, &buf), @as([*c]u8, &token.string));
            return 0;
        }
    } else if (token.type == c.TT_PUNCTUATION) {
        if (subtype < 0) {
            c.ScriptError(script, @constCast("BUG: wrong punctuation subtype"));
            return 0;
        }
        if (token.subtype != subtype) {
            c.ScriptError(script, @constCast("expected %s, found %s"), PunctuationFromNum(script, subtype), @as([*c]u8, &token.string));
            return 0;
        }
    }
    return 1;
}

export fn PS_ExpectAnyToken(script: *c.script_t, token: *c.token_t) c_int {
    if (PS_ReadToken(script, token) == 0) {
        c.ScriptError(script, @constCast("couldn't read expected token"));
        return 0;
    }
    return 1;
}

export fn PS_CheckTokenString(script: *c.script_t, string: [*c]u8) c_int {
    var tok: c.token_t = undefined;
    if (PS_ReadToken(script, &tok) == 0) return 0;
    if (same(&tok.string, string)) return 1;
    // (the line count stays where it got to)
    script.script_p = script.lastscript_p;
    return 0;
}

export fn PS_CheckTokenType(script: *c.script_t, @"type": c_int, subtype: c_int, token: *c.token_t) c_int {
    var tok: c.token_t = undefined;
    if (PS_ReadToken(script, &tok) == 0) return 0;
    if (tok.type == @"type" and tok.subtype & subtype == subtype) {
        token.* = tok;
        return 1;
    }
    script.script_p = script.lastscript_p;
    return 0;
}

export fn PS_SkipUntilString(script: *c.script_t, string: [*c]u8) c_int {
    var token: c.token_t = undefined;
    while (PS_ReadToken(script, &token) != 0) {
        if (same(&token.string, string)) return 1;
    }
    return 0;
}

export fn PS_UnreadLastToken(script: *c.script_t) void {
    script.tokenavailable = 1;
}

export fn PS_UnreadToken(script: *c.script_t, token: *c.token_t) void {
    script.token = token.*;
    script.tokenavailable = 1;
}

/// The next char of the white space read before the last token, 0 at its end
export fn PS_NextWhiteSpaceChar(script: *c.script_t) u8 {
    // (not past the script's zero: after a read that ended there the end of
    // the white space was the one before, and the C read on past its buffer)
    if (script.whitespace_p != script.endwhitespace_p and script.whitespace_p[0] != 0) {
        const ch = script.whitespace_p[0];
        script.whitespace_p += 1;
        return ch;
    }
    return 0;
}

fn stripQuotes(string: [*c]u8, quote: u8) void {
    var len = str(string).len;
    if (string[0] == quote) {
        std.mem.copyForwards(u8, string[0..len], string[1 .. len + 1]);
        len -= 1;
    }
    if (len != 0 and string[len - 1] == quote) string[len - 1] = 0;
}

export fn StripDoubleQuotes(string: [*c]u8) void {
    stripQuotes(string, '"');
}

export fn StripSingleQuotes(string: [*c]u8) void {
    stripQuotes(string, '\'');
}

export fn ReadSignedFloat(script: *c.script_t) f64 {
    var token: c.token_t = undefined;
    var sign: f64 = 1.0;
    _ = PS_ExpectAnyToken(script, &token);
    if (same(&token.string, "-")) {
        sign = -1.0;
        _ = PS_ExpectTokenType(script, c.TT_NUMBER, 0, &token);
    } else if (token.type != c.TT_NUMBER) {
        c.ScriptError(script, @constCast("expected float value, found %s\n"), @as([*c]u8, &token.string));
    }
    return sign * token.floatvalue;
}

export fn ReadSignedInt(script: *c.script_t) c_long {
    var token: c.token_t = undefined;
    var sign: c_ulong = 1;
    _ = PS_ExpectAnyToken(script, &token);
    if (same(&token.string, "-")) {
        sign = @bitCast(@as(c_long, -1));
        _ = PS_ExpectTokenType(script, c.TT_NUMBER, c.TT_INTEGER, &token);
    } else if (token.type != c.TT_NUMBER or token.subtype == c.TT_FLOAT) {
        c.ScriptError(script, @constCast("expected integer value, found %s\n"), @as([*c]u8, &token.string));
    }
    return @bitCast(sign *% token.intvalue);
}

export fn SetScriptFlags(script: *c.script_t, flags: c_int) void {
    script.flags = flags;
}

export fn GetScriptFlags(script: *c.script_t) c_int {
    return script.flags;
}

export fn ResetScript(script: *c.script_t) void {
    script.script_p = script.buffer;
    script.lastscript_p = script.buffer;
    script.whitespace_p = null;
    script.endwhitespace_p = null;
    script.tokenavailable = 0;
    script.line = 1;
    script.lastline = 1;
    script.token = std.mem.zeroes(c.token_t);
}

export fn EndOfScript(script: *c.script_t) c_int {
    return @intFromBool(@intFromPtr(script.end_p) <= @intFromPtr(script.script_p));
}

/// The script and its text in one block of the bot library's memory
fn newScript(name: [*c]const u8, length: usize) *c.script_t {
    const block: [*]u8 = @ptrCast(c.GetClearedMemory(@intCast(@sizeOf(c.script_t) + length + 1)).?);
    const script = memory(c.script_t, block);
    script.* = std.mem.zeroes(c.script_t);
    c.Q_strncpyz(&script.filename, name, script.filename.len);
    script.buffer = block + @sizeOf(c.script_t);
    script.buffer[length] = 0;
    script.length = @intCast(length);
    script.script_p = script.buffer;
    script.lastscript_p = script.buffer;
    script.end_p = script.buffer + length;
    script.tokenavailable = 0;
    script.line = 1;
    script.lastline = 1;
    SetScriptPunctuations(script, null);
    return script;
}

export fn LoadScriptFile(filename: [*c]const u8) ?*c.script_t {
    var pathname: [c.MAX_QPATH]u8 = undefined;
    if (basefolder[0] != 0) {
        c.Com_sprintf(&pathname, pathname.len, "%s/%s", @as([*c]u8, &basefolder), filename);
    } else {
        c.Com_sprintf(&pathname, pathname.len, "%s", filename);
    }
    var fp: c.fileHandle_t = 0;
    const length = c.botimport.FS_FOpenFile.?(&pathname, &fp, c.FS_READ);
    if (fp == 0) return null;
    const script = newScript(filename, @intCast(length));
    _ = c.botimport.FS_Read.?(script.buffer, length, fp);
    c.botimport.FS_FCloseFile.?(fp);
    // (the end stays where it was)
    script.length = c.COM_Compress(script.buffer);
    return script;
}

export fn LoadScriptMemory(ptr: [*c]u8, length: c_int, name: [*c]u8) ?*c.script_t {
    const n: usize = @intCast(length);
    const script = newScript(name, n);
    @memcpy(script.buffer[0..n], ptr[0..n]);
    return script;
}

export fn FreeScript(script: *c.script_t) void {
    if (script.punctuationtable != null) c.FreeMemory(@ptrCast(script.punctuationtable));
    c.FreeMemory(script);
}

export fn PS_SetBaseFolder(path: [*c]u8) void {
    c.Com_sprintf(&basefolder, basefolder.len, "%s", path);
}
