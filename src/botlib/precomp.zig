//! The bot library's precompiler (was code/botlib/l_precomp.c): tokens from
//! script.zig with C's #define (with parameters, # and ##), #undef, #include,
//! #if/#ifdef/#ifndef/#elif/#else/#endif, #eval, #evalfloat, $evalint() and
//! $evalfloat(), and strings next to each other joined.  The UI and cgame read
//! their menus and HUD through the handles at the end (PC_LoadSourceHandle);
//! the bot library's C reads its characters, chats, items and weights.
//!
//! Faults of the C fixed here and in it (the reference of parse_test.zig):
//!  - __DATE__ and __TIME__ freed ctime's static buffer;
//!  - ## made names and strings longer than a token without a check;
//!  - #include copied the include path and a name of up to 1023 chars into 64
//!    bytes, and its <> form bounded the wrong length;
//!  - "#if defined" at the end of a line, and a binary operator without its
//!    second value ("#if ++ 1"), followed null pointers;
//!  - #if arithmetic overflowed a long, divided its smallest by -1 (a trap)
//!    and shifted by more than its bits or by a negative count;
//!  - #eval's and $evalint's tokens, the sign before them and # of an
//!    argument had values from the stack; abs() of a long went through an int;
//!  - PC_RemoveGlobalDefine freed a define it left in the list;
//!  - PC_SetIncludePath looked before an empty path;
//!  - an expected number of the wrong kind was named after junk;
//!  - an #if or $evalint that couldn't be evaluated, or a ## that couldn't
//!    merge, left its tokens, and a define from a string (PC_AddDefine,
//!    PC_AddGlobalDefine) that failed, a file included again while open and a
//!    define's own name in its body were left, and so were a macro's
//!    arguments when they couldn't all be read;
//!  - defines that expand into each other (A is B, B is A) went on until
//!    memory ran out; past 1024 expansions with no token of the script read
//!    between it is an error now;
//!  - after a name too long, PC_ReadTokenHandle copied the token without its
//!    zero past the end of the UI's or cgame's pc_token_t, and at the end of
//!    the scripts it copied a token it hadn't set.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
const script = @import("script.zig");

// (as a usize: it is a c_int where l_script.h's comes after one of its own)
const MAX_TOKEN: usize = c.MAX_TOKEN;
const MAX_PATH = c.MAX_QPATH;
const MAX_DEFINEPARMS = 128;
const DEFINEHASHSIZE = 1024;
const MAX_SOURCEFILES = 64;

const Token = c.token_t;
const TokenPtr = [*c]c.token_t;
const Define = c.define_t;
const DefinePtr = [*c]c.define_t;
const Source = c.source_t;

/// Tokens copied and not freed (as the C counts them)
var numtokens: c_int = 0;
/// Added to every source loaded
var globaldefines: DefinePtr = null;
var sourceFiles: [MAX_SOURCEFILES][*c]Source = @splat(null);

fn str(s: [*c]const u8) []const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(s)));
}

fn same(a: [*c]const u8, b: [*c]const u8) bool {
    return std.mem.eql(u8, str(a), str(b));
}

fn is(a: [*c]const u8, b: []const u8) bool {
    return std.mem.eql(u8, str(a), b);
}

fn text(t: anytype) [*c]u8 {
    return @ptrCast(&t.*.string);
}

fn err(source: *Source, comptime fmt: []const u8, args: anytype) void {
    @call(.auto, c.SourceError, .{ source, @as([*c]u8, @constCast(fmt.ptr)) } ++ args);
}

fn warn(source: *Source, comptime fmt: []const u8, args: anytype) void {
    @call(.auto, c.SourceWarning, .{ source, @as([*c]u8, @constCast(fmt.ptr)) } ++ args);
}

fn pushIndent(source: *Source, @"type": c_int, skip: bool) void {
    const indent = script.memory(c.indent_t, c.GetMemory(@sizeOf(c.indent_t)));
    indent.type = @"type";
    indent.script = source.scriptstack;
    indent.skip = @intFromBool(skip);
    source.skip += indent.skip;
    indent.next = source.indentstack;
    source.indentstack = indent;
}

fn popIndent(source: *Source, @"type": *c_int, skip: *c_int) void {
    @"type".* = 0;
    skip.* = 0;
    const indent = source.indentstack;
    if (indent == null) return;
    // only one of the script being read
    if (indent.*.script != source.scriptstack) return;
    @"type".* = indent.*.type;
    skip.* = indent.*.skip;
    source.indentstack = indent.*.next;
    source.skip -= indent.*.skip;
    c.FreeMemory(indent);
}

fn pushScript(source: *Source, s: *c.script_t) void {
    var on = source.scriptstack;
    while (on != null) : (on = on.*.next) {
        if (c.Q_stricmp(&on.*.filename, &s.filename) == 0) {
            err(source, "%s recursively included", .{@as([*c]u8, &s.filename)});
            // (the C left it)
            c.FreeScript(s);
            return;
        }
    }
    s.next = source.scriptstack;
    source.scriptstack = s;
}

fn copyToken(token: *const Token) *Token {
    const t = script.memory(Token, c.GetMemory(@sizeOf(Token)));
    t.* = token.*;
    t.next = null;
    numtokens += 1;
    return t;
}

fn freeToken(token: TokenPtr) void {
    c.FreeMemory(token);
    numtokens -= 1;
}

fn readSourceToken(source: *Source, token: *Token) bool {
    while (source.tokens == null) {
        if (c.PS_ReadToken(source.scriptstack, token) != 0) {
            source.expansions = 0;
            return true;
        }
        if (c.EndOfScript(source.scriptstack) != 0) {
            while (source.indentstack != null and source.indentstack.*.script == source.scriptstack) {
                warn(source, "missing #endif", .{});
                var t: c_int = undefined;
                var skip: c_int = undefined;
                popIndent(source, &t, &skip);
            }
        }
        if (source.scriptstack.*.next == null) return false;
        const s = source.scriptstack;
        source.scriptstack = s.*.next;
        c.FreeScript(s);
    }
    const t = source.tokens;
    token.* = t.*;
    source.tokens = t.*.next;
    freeToken(t);
    return true;
}

fn unreadSourceToken(source: *Source, token: *const Token) void {
    const t = copyToken(token);
    t.next = source.tokens;
    source.tokens = t;
}

/// The arguments read so far, when they couldn't all be read (the C left them)
fn freeParms(parms: []TokenPtr, numparms: c_int) void {
    for (parms[0..cast(usize, numparms)]) |*p| {
        freeList(p.*);
        p.* = null;
    }
}

/// The tokens of each of a macro's arguments, from its ( to its )
fn readDefineParms(source: *Source, define: *Define, parms: []TokenPtr) bool {
    var token: Token = undefined;
    if (!readSourceToken(source, &token)) {
        err(source, "define %s missing parms", .{define.name});
        return false;
    }
    if (parms.len < define.numparms) {
        err(source, "define with more than %d parameters", .{cast(c_int, parms.len)});
        return false;
    }
    for (parms[0..cast(usize, define.numparms)]) |*p| p.* = null;
    if (!is(&token.string, "(")) {
        unreadSourceToken(source, &token);
        err(source, "define %s missing parms", .{define.name});
        return false;
    }
    var done = false;
    var numparms: usize = 0;
    var indent: c_int = 0;
    while (!done) {
        if (parms.len <= numparms) {
            err(source, "define %s with too many parms", .{define.name});
            freeParms(parms, define.numparms);
            return false;
        }
        if (define.numparms <= numparms) {
            warn(source, "define %s has too many parms", .{define.name});
            freeParms(parms, define.numparms);
            return false;
        }
        parms[numparms] = null;
        var lastcomma = true;
        var last: TokenPtr = null;
        while (!done) {
            if (!readSourceToken(source, &token)) {
                err(source, "define %s incomplete", .{define.name});
                freeParms(parms, define.numparms);
                return false;
            }
            if (is(&token.string, ",") and indent <= 0) {
                if (lastcomma) warn(source, "too many comma's", .{});
                lastcomma = true;
                break;
            }
            lastcomma = false;
            if (is(&token.string, "(")) {
                indent += 1;
                continue;
            } else if (is(&token.string, ")")) {
                indent -= 1;
                if (indent <= 0) {
                    if (parms[cast(usize, define.numparms - 1)] == null) warn(source, "too few define parms", .{});
                    done = true;
                    break;
                }
            }
            if (numparms < define.numparms) {
                const t = copyToken(&token);
                t.next = null;
                if (last != null) last.*.next = t else parms[numparms] = t;
                last = t;
            }
        }
        numparms += 1;
    }
    return true;
}

/// "the tokens" (as # makes of an argument)
fn stringizeTokens(tokens: TokenPtr, token: *Token) void {
    token.type = c.TT_STRING;
    token.whitespace_p = null;
    token.endwhitespace_p = null;
    var len: usize = 0;
    token.string[0] = '"';
    len = 1;
    var t = tokens;
    while (t != null) : (t = t.*.next) {
        const s = str(text(t));
        const n = @min(s.len, MAX_TOKEN - len - 1);
        @memcpy(token.string[len..][0..n], s[0..n]);
        len += n;
    }
    if (len < MAX_TOKEN - 1) {
        token.string[len] = '"';
        len += 1;
    }
    token.string[len] = 0;
}

/// a ## b: names with names or numbers, strings with strings
fn mergeTokens(t1: *Token, t2: *Token) bool {
    const a = str(&t1.string).len;
    const b = str(&t2.string).len;
    if (t1.type == c.TT_NAME and (t2.type == c.TT_NAME or t2.type == c.TT_NUMBER)) {
        if (MAX_TOKEN <= a + b) return false;
        @memcpy(t1.string[a..][0 .. b + 1], t2.string[0 .. b + 1]);
        return true;
    }
    if (t1.type == c.TT_STRING and t2.type == c.TT_STRING) {
        // without t1's closing quote and t2's opening one
        if (MAX_TOKEN <= a - 1 + b - 1) return false;
        @memcpy(t1.string[a - 1 ..][0..b], t2.string[1 .. b + 1]);
        return true;
    }
    return false;
}

fn nameHash(name: [*c]const u8) usize {
    var hash: u32 = 0;
    var i: u32 = 0;
    while (name[i] != 0) : (i += 1) {
        const ch: i32 = @as(i8, @bitCast(name[i]));
        hash +%= @as(u32, @bitCast(ch)) *% (119 + i);
    }
    // (the bits kept are the same as with C's int)
    hash = (hash ^ (hash >> 10) ^ (hash >> 20)) & (DEFINEHASHSIZE - 1);
    return hash;
}

fn addDefineToHash(define: *Define, hash: [*c]DefinePtr) void {
    const h = nameHash(define.name);
    define.hashnext = hash[h];
    hash[h] = define;
}

fn findHashedDefine(hash: [*c]DefinePtr, name: [*c]const u8) ?*Define {
    var d = hash[nameHash(name)];
    while (d != null) : (d = d.*.hashnext) {
        if (same(d.*.name, name)) return d;
    }
    return null;
}

/// The define hash of a source, in the bot library's memory
fn newHash() [*c]DefinePtr {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(c.GetClearedMemory(DEFINEHASHSIZE * @sizeOf(DefinePtr))));
}

/// The number of the macro's parameter of that name, or -1
fn findDefineParm(define: *Define, name: [*c]const u8) c_int {
    var i: c_int = 0;
    var p = define.parms;
    while (p != null) : (p = p.*.next) {
        if (same(text(p), name)) return i;
        i += 1;
    }
    return -1;
}

fn freeList(first: TokenPtr) void {
    var t = first;
    while (t != null) {
        const next = t.*.next;
        freeToken(t);
        t = next;
    }
}

fn freeDefine(define: *Define) void {
    freeList(define.parms);
    freeList(define.tokens);
    c.FreeMemory(define.name);
    c.FreeMemory(define);
}

fn newName(name: [*c]const u8) [*c]u8 {
    const s = str(name);
    const copy: [*]u8 = @ptrCast(c.GetMemory(cast(c_ulong, s.len + 1)).?);
    @memcpy(copy[0 .. s.len + 1], name[0 .. s.len + 1]);
    return copy;
}

export fn PC_AddBuiltinDefines(source: *Source) void {
    const builtins = [_]struct { [*:0]const u8, c_int }{
        .{ "__LINE__", c.BUILTIN_LINE },
        .{ "__FILE__", c.BUILTIN_FILE },
        .{ "__DATE__", c.BUILTIN_DATE },
        .{ "__TIME__", c.BUILTIN_TIME },
    };
    for (builtins) |b| {
        const define = script.memory(Define, c.GetMemory(@sizeOf(Define)));
        define.* = std.mem.zeroes(Define);
        define.name = newName(b[0]);
        define.flags |= c.DEFINE_FIXED;
        define.builtin = b[1];
        addDefineToHash(define, source.definehash);
    }
}

extern fn time(t: ?*c.time_t) c.time_t;
extern fn ctime(t: *const c.time_t) [*c]u8;
extern fn snprintf(buf: [*c]u8, size: usize, fmt: [*:0]const u8, ...) c_int;

fn expandBuiltinDefine(source: *Source, deftoken: *Token, define: *Define, first: *TokenPtr, last: *TokenPtr) bool {
    const token = copyToken(deftoken);
    switch (define.builtin) {
        c.BUILTIN_LINE => {
            _ = snprintf(&token.string, MAX_TOKEN, "%d", deftoken.line);
            token.intvalue = @bitCast(@as(c_long, deftoken.line));
            token.floatvalue = cast(f64, deftoken.line);
            token.type = c.TT_NUMBER;
            token.subtype = c.TT_DECIMAL | c.TT_INTEGER;
        },
        c.BUILTIN_FILE => {
            const name = str(&source.scriptstack.*.filename);
            @memcpy(token.string[0 .. name.len + 1], source.scriptstack.*.filename[0 .. name.len + 1]);
            token.type = c.TT_NAME;
            token.subtype = cast(c_int, name.len);
        },
        c.BUILTIN_DATE, c.BUILTIN_TIME => {
            // "Mmm dd yyyy" or "hh:mm:ss" from ctime's "Www Mmm dd hh:mm:ss yyyy\n"
            var t = time(null);
            const now = ctime(&t);
            var w: std.Io.Writer = .fixed(&token.string);
            w.writeByte('"') catch {};
            if (define.builtin == c.BUILTIN_DATE) {
                w.writeAll(now[4..11]) catch {};
                w.writeAll(now[20..24]) catch {};
            } else {
                w.writeAll(now[11..19]) catch {};
            }
            w.writeAll("\"\x00") catch {};
            token.type = c.TT_NAME;
            token.subtype = cast(c_int, str(&token.string).len);
        },
        else => {
            first.* = null;
            last.* = null;
            return true;
        },
    }
    first.* = token;
    last.* = token;
    return true;
}

fn append(first: *TokenPtr, last: *TokenPtr, t: *Token) void {
    t.next = null;
    if (last.* != null) last.*.*.next = t else first.* = t;
    last.* = t;
}

fn expandDefine(source: *Source, deftoken: *Token, define: *Define, firsttoken: *TokenPtr, lasttoken: *TokenPtr) bool {
    if (define.builtin != 0) return expandBuiltinDefine(source, deftoken, define, firsttoken, lasttoken);
    var parms: [MAX_DEFINEPARMS]TokenPtr = undefined;
    if (define.numparms != 0) {
        if (!readDefineParms(source, define, &parms)) return false;
    }
    var first: TokenPtr = null;
    var last: TokenPtr = null;
    var dt = define.tokens;
    while (dt != null) : (dt = dt.*.next) {
        var parmnum: c_int = -1;
        if (dt.*.type == c.TT_NAME) parmnum = findDefineParm(define, text(dt));
        if (0 <= parmnum) {
            var pt = parms[cast(usize, parmnum)];
            while (pt != null) : (pt = pt.*.next) append(&first, &last, copyToken(pt));
            continue;
        }
        var t: *Token = undefined;
        if (dt.*.string[0] == '#' and dt.*.string[1] == 0) {
            // # and a parameter: its argument as a string
            parmnum = if (dt.*.next != null) findDefineParm(define, text(dt.*.next)) else -1;
            if (parmnum < 0) {
                warn(source, "stringizing operator without define parameter", .{});
                continue;
            }
            dt = dt.*.next;
            var token = std.mem.zeroes(Token);
            stringizeTokens(parms[cast(usize, parmnum)], &token);
            t = copyToken(&token);
        } else {
            t = copyToken(dt);
        }
        append(&first, &last, t);
    }
    // a ## b
    var t = first;
    while (t != null) {
        const next = t.*.next;
        if (next != null and next.*.string[0] == '#' and next.*.string[1] == '#') {
            const t2 = next.*.next;
            if (t2 != null) {
                if (!mergeTokens(t, t2)) {
                    err(source, "can't merge %s with %s", .{ text(t), text(t2) });
                    // (the C left the expansion and the arguments)
                    freeList(first);
                    for (parms[0..cast(usize, define.numparms)]) |p| freeList(p);
                    return false;
                }
                freeToken(next);
                t.*.next = t2.*.next;
                if (t2 == last) last = t;
                freeToken(t2);
                continue;
            }
        }
        t = next;
    }
    firsttoken.* = first;
    lasttoken.* = last;
    for (parms[0..cast(usize, define.numparms)]) |p| freeList(p);
    return true;
}

/// The macro's tokens next to read; false if there are none
/// Defines expanded with no token of the script read between, past which they
/// expand into each other (the menus and bot files need 1)
const MAX_EXPANSIONS = 1024;

fn expandDefineIntoSource(source: *Source, deftoken: *Token, define: *Define) bool {
    // (defines that expand into each other, A as B and B as A, went on until
    // memory ran out)
    source.expansions += 1;
    if (MAX_EXPANSIONS < source.expansions) {
        err(source, "define %s expands into itself", .{text(deftoken)});
        return false;
    }
    var first: TokenPtr = undefined;
    var last: TokenPtr = undefined;
    if (!expandDefine(source, deftoken, define, &first, &last)) return false;
    if (first != null and last != null) {
        last.*.next = source.tokens;
        source.tokens = first;
        return true;
    }
    return false;
}

const separator: u8 = if (@import("builtin").os.tag == .windows) '\\' else '/';

/// One separator where there were more, and the system's
fn convertPath(path: [*c]u8) void {
    var len = str(path).len;
    var i: usize = 0;
    while (i < len) {
        if ((path[i] == '\\' or path[i] == '/') and (path[i + 1] == '\\' or path[i + 1] == '/')) {
            std.mem.copyForwards(u8, path[i..len], path[i + 1 .. len + 1]);
            len -= 1;
        } else i += 1;
    }
    for (path[0..len]) |*ch| {
        if (ch.* == '/' or ch.* == '\\') ch.* = separator;
    }
}

fn directiveInclude(source: *Source) bool {
    if (0 < source.skip) return true;
    var token: Token = undefined;
    var path: [MAX_PATH]u8 = undefined;
    path[0] = 0;
    if (!readSourceToken(source, &token) or 0 < token.linescrossed) {
        err(source, "#include without file name", .{});
        return false;
    }
    var s: ?*c.script_t = null;
    if (token.type == c.TT_STRING) {
        c.StripDoubleQuotes(&token.string);
        convertPath(&token.string);
        s = c.LoadScriptFile(&token.string);
        if (s == null) {
            c.Q_strncpyz(&path, &source.includepath, path.len);
            c.Q_strcat(&path, path.len, &token.string);
            s = c.LoadScriptFile(&path);
        }
    } else if (token.type == c.TT_PUNCTUATION and token.string[0] == '<') {
        c.Q_strncpyz(&path, &source.includepath, path.len);
        while (readSourceToken(source, &token)) {
            if (0 < token.linescrossed) {
                unreadSourceToken(source, &token);
                break;
            }
            if (token.type == c.TT_PUNCTUATION and token.string[0] == '>') break;
            c.Q_strcat(&path, path.len, &token.string);
        }
        if (token.string[0] != '>') warn(source, "#include missing trailing >", .{});
        if (path[0] == 0) {
            err(source, "#include without file name between < >", .{});
            return false;
        }
        convertPath(&path);
        s = c.LoadScriptFile(&path);
    } else {
        err(source, "#include without file name", .{});
        return false;
    }
    const found = s orelse {
        err(source, "file %s not found", .{@as([*c]u8, &path)});
        return false;
    };
    pushScript(source, found);
    return true;
}

/// A token of the line; a \ goes on to the next
export fn PC_ReadLine(source: *Source, token: *Token) c_int {
    var crossline: c_int = 0;
    while (true) {
        if (!readSourceToken(source, token)) return 0;
        if (crossline < token.linescrossed) {
            unreadSourceToken(source, token);
            return 0;
        }
        crossline = 1;
        if (!is(&token.string, "\\")) return 1;
    }
}

/// (as addresses: after a read that failed the end is null, which C
/// subtracted from the start, so on 32-bit it could be white space)
export fn PC_WhiteSpaceBeforeToken(token: *Token) c_int {
    return @intFromBool(@intFromPtr(token.whitespace_p) < @intFromPtr(token.endwhitespace_p));
}

fn clearTokenWhiteSpace(token: *Token) void {
    token.whitespace_p = null;
    token.endwhitespace_p = null;
    token.linescrossed = 0;
}

fn directiveUndef(source: *Source) bool {
    if (0 < source.skip) return true;
    var token: Token = undefined;
    if (PC_ReadLine(source, &token) == 0) {
        err(source, "undef without name", .{});
        return false;
    }
    if (token.type != c.TT_NAME) {
        unreadSourceToken(source, &token);
        err(source, "expected name, found %s", .{text(&token)});
        return false;
    }
    const h = nameHash(&token.string);
    var lastdefine: DefinePtr = null;
    var define = source.definehash[h];
    while (define != null) : (define = define.*.hashnext) {
        if (same(define.*.name, &token.string)) {
            if (define.*.flags & c.DEFINE_FIXED != 0) {
                warn(source, "can't undef %s", .{text(&token)});
            } else {
                if (lastdefine != null) lastdefine.*.hashnext = define.*.hashnext else source.definehash[h] = define.*.hashnext;
                freeDefine(define);
            }
            break;
        }
        lastdefine = define;
    }
    return true;
}

fn directiveDefine(source: *Source) bool {
    if (0 < source.skip) return true;
    var token: Token = undefined;
    if (PC_ReadLine(source, &token) == 0) {
        err(source, "#define without name", .{});
        return false;
    }
    if (token.type != c.TT_NAME) {
        unreadSourceToken(source, &token);
        err(source, "expected name after #define, found %s", .{text(&token)});
        return false;
    }
    if (findHashedDefine(source.definehash, &token.string)) |old| {
        if (old.*.flags & c.DEFINE_FIXED != 0) {
            err(source, "can't redefine %s", .{text(&token)});
            return false;
        }
        warn(source, "redefinition of %s", .{text(&token)});
        unreadSourceToken(source, &token);
        if (!directiveUndef(source)) return false;
    }
    const define = script.memory(Define, c.GetMemory(@sizeOf(Define)));
    define.* = std.mem.zeroes(Define);
    define.name = newName(&token.string);
    addDefineToHash(define, source.definehash);
    if (PC_ReadLine(source, &token) == 0) return true;
    if (PC_WhiteSpaceBeforeToken(&token) == 0 and is(&token.string, "(")) {
        var last: TokenPtr = null;
        if (PC_CheckTokenString(source, @constCast(")")) == 0) {
            while (true) {
                if (PC_ReadLine(source, &token) == 0) {
                    err(source, "expected define parameter", .{});
                    return false;
                }
                if (token.type != c.TT_NAME) {
                    err(source, "invalid define parameter", .{});
                    return false;
                }
                if (0 <= findDefineParm(define, &token.string)) {
                    err(source, "two the same define parameters", .{});
                    return false;
                }
                const t = copyToken(&token);
                clearTokenWhiteSpace(t);
                var first = define.parms;
                append(&first, &last, t);
                define.parms = first;
                define.numparms += 1;
                if (PC_ReadLine(source, &token) == 0) {
                    err(source, "define parameters not terminated", .{});
                    return false;
                }
                if (is(&token.string, ")")) break;
                if (!is(&token.string, ",")) {
                    err(source, "define not terminated", .{});
                    return false;
                }
            }
        }
        if (PC_ReadLine(source, &token) == 0) return true;
    }
    var last: TokenPtr = null;
    while (true) {
        const t = copyToken(&token);
        if (t.type == c.TT_NAME and same(&t.string, define.name)) {
            err(source, "recursive define (removed recursion)", .{});
            // (the C left the copy)
            freeToken(t);
        } else {
            clearTokenWhiteSpace(t);
            var first = define.tokens;
            append(&first, &last, t);
            define.tokens = first;
        }
        if (PC_ReadLine(source, &token) == 0) break;
    }
    if (last != null) {
        if (is(text(define.tokens), "##") or is(text(last), "##")) {
            err(source, "define with misplaced ##", .{});
            return false;
        }
    }
    return true;
}

fn defineFromString(string: [*c]u8) DefinePtr {
    const s = c.LoadScriptMemory(string, cast(c_int, str(string).len), @constCast("*extern"));
    var src = std.mem.zeroes(Source);
    @memcpy(src.filename[0..8], "*extern\x00");
    src.scriptstack = s;
    src.definehash = newHash();
    const res = directiveDefine(&src);
    freeList(src.tokens);
    src.tokens = null;
    var def: DefinePtr = null;
    for (src.definehash[0..DEFINEHASHSIZE]) |d| {
        if (d != null) {
            def = d;
            break;
        }
    }
    c.FreeMemory(@ptrCast(src.definehash));
    c.FreeScript(s);
    if (res) return def;
    // (the C freed it only if src.defines, which the hash leaves empty)
    if (def) |d| freeDefine(d);
    return null;
}

export fn PC_AddDefine(source: *Source, string: [*c]u8) c_int {
    const define = defineFromString(string);
    if (define == null) return 0;
    addDefineToHash(define, source.definehash);
    return 1;
}

export fn PC_AddGlobalDefine(string: [*c]u8) c_int {
    const define = defineFromString(string);
    if (define == null) return 0;
    define.*.next = globaldefines;
    globaldefines = define;
    return 1;
}

export fn PC_RemoveGlobalDefine(name: [*c]u8) c_int {
    var link: *DefinePtr = &globaldefines;
    while (link.* != null) : (link = &link.*.*.next) {
        const define = link.*;
        if (same(define.*.name, name)) {
            link.* = define.*.next;
            freeDefine(define);
            return 1;
        }
    }
    return 0;
}

export fn PC_RemoveAllGlobalDefines() void {
    while (globaldefines != null) {
        const define = globaldefines;
        globaldefines = define.*.next;
        freeDefine(define);
    }
}

fn copyList(from: TokenPtr) TokenPtr {
    var first: TokenPtr = null;
    var last: TokenPtr = null;
    var t = from;
    while (t != null) : (t = t.*.next) append(&first, &last, copyToken(t));
    return first;
}

fn copyDefine(define: *Define) *Define {
    const d = script.memory(Define, c.GetMemory(@sizeOf(Define)));
    d.name = newName(define.name);
    d.flags = define.flags;
    d.builtin = define.builtin;
    d.numparms = define.numparms;
    d.next = null;
    d.hashnext = null;
    d.tokens = copyList(define.tokens);
    d.parms = copyList(define.parms);
    return d;
}

fn addGlobalDefinesToSource(source: *Source) void {
    var define = globaldefines;
    while (define != null) : (define = define.*.next) addDefineToHash(copyDefine(define), source.definehash);
}

fn directiveIfDef(source: *Source, @"type": c_int) bool {
    var token: Token = undefined;
    if (PC_ReadLine(source, &token) == 0) {
        err(source, "#ifdef without name", .{});
        return false;
    }
    if (token.type != c.TT_NAME) {
        unreadSourceToken(source, &token);
        err(source, "expected name after #ifdef, found %s", .{text(&token)});
        return false;
    }
    const d = findHashedDefine(source.definehash, &token.string);
    pushIndent(source, @"type", (@"type" == c.INDENT_IFDEF) == (d == null));
    return true;
}

fn directiveElse(source: *Source) bool {
    var t: c_int = undefined;
    var skip: c_int = undefined;
    popIndent(source, &t, &skip);
    if (t == 0) {
        err(source, "misplaced #else", .{});
        return false;
    }
    if (t == c.INDENT_ELSE) {
        err(source, "#else after #else", .{});
        return false;
    }
    pushIndent(source, c.INDENT_ELSE, skip == 0);
    return true;
}

fn directiveEndif(source: *Source) bool {
    var t: c_int = undefined;
    var skip: c_int = undefined;
    popIndent(source, &t, &skip);
    if (t == 0) {
        err(source, "misplaced #endif", .{});
        return false;
    }
    return true;
}

fn operatorPriority(op: c_int) c_int {
    return switch (op) {
        c.P_MUL, c.P_DIV, c.P_MOD => 15,
        c.P_ADD, c.P_SUB => 14,
        c.P_LOGIC_AND => 7,
        c.P_LOGIC_OR => 6,
        c.P_LOGIC_GEQ, c.P_LOGIC_LEQ, c.P_LOGIC_GREATER, c.P_LOGIC_LESS => 12,
        c.P_LOGIC_EQ, c.P_LOGIC_UNEQ => 11,
        c.P_LOGIC_NOT, c.P_BIN_NOT => 16,
        c.P_RSHIFT, c.P_LSHIFT => 13,
        c.P_BIN_AND => 10,
        c.P_BIN_OR => 8,
        c.P_BIN_XOR => 9,
        c.P_COLON, c.P_QUESTIONMARK => 5,
        else => 0,
    };
}

const Operator = struct {
    operator: c_int,
    priority: c_int,
    parentheses: c_int,
    prev: ?*Operator,
    next: ?*Operator,
};

const Value = struct {
    intvalue: c_long,
    floatvalue: f64,
    parentheses: c_int,
    prev: ?*Value,
    next: ?*Value,
};

const MAX_VALUES = 64;
const MAX_OPERATORS = 64;

fn unary(op: c_int) bool {
    return op == c.P_LOGIC_NOT or op == c.P_BIN_NOT;
}

/// The count of a shift, as x86 takes it
fn shiftOf(n: c_long) std.math.Log2Int(c_ulong) {
    return @truncate(@as(c_ulong, @bitCast(n)));
}

fn truth(b: bool) c_long {
    return @intFromBool(b);
}

fn ftruth(b: bool) f64 {
    return cast(f64, @intFromBool(b));
}

/// The value of an #if's or a $eval's expression
fn evaluateTokens(source: *Source, tokens: TokenPtr, intvalue: ?*c_long, floatvalue: ?*f64, integer: bool) bool {
    var operator_heap: [MAX_OPERATORS]Operator = undefined;
    var numoperators: usize = 0;
    var value_heap: [MAX_VALUES]Value = undefined;
    var numvalues: usize = 0;
    var firstoperator: ?*Operator = null;
    var lastoperator: ?*Operator = null;
    var firstvalue: ?*Value = null;
    var lastvalue: ?*Value = null;
    var brace = false;
    var parentheses: c_int = 0;
    var failed = false;
    var lastwasvalue = false;
    var negativevalue = false;
    if (intvalue) |p| p.* = 0;
    if (floatvalue) |p| p.* = 0;

    var t = tokens;
    while (t != null) : (t = t.*.next) {
        switch (t.*.type) {
            c.TT_NAME => name: {
                if (lastwasvalue or negativevalue) {
                    err(source, "syntax error in #if/#elif", .{});
                    failed = true;
                    break :name;
                }
                if (!is(text(t), "defined")) {
                    err(source, "undefined name %s in #if/#elif", .{text(t)});
                    failed = true;
                    break :name;
                }
                t = t.*.next;
                if (t != null and is(text(t), "(")) {
                    brace = true;
                    t = t.*.next;
                }
                if (t == null or t.*.type != c.TT_NAME) {
                    err(source, "defined without name in #if/#elif", .{});
                    failed = true;
                    break :name;
                }
                if (MAX_VALUES <= numvalues) {
                    err(source, "out of value space\n", .{});
                    failed = true;
                    break :name;
                }
                const v = &value_heap[numvalues];
                numvalues += 1;
                const yes = findHashedDefine(source.definehash, text(t)) != null;
                v.intvalue = truth(yes);
                v.floatvalue = ftruth(yes);
                v.parentheses = parentheses;
                v.next = null;
                v.prev = lastvalue;
                if (lastvalue) |l| l.next = v else firstvalue = v;
                lastvalue = v;
                if (brace) {
                    t = t.*.next;
                    if (t == null or !is(text(t), ")")) {
                        err(source, "defined without ) in #if/#elif", .{});
                        failed = true;
                        break :name;
                    }
                }
                brace = false;
                lastwasvalue = true;
            },
            c.TT_NUMBER => number: {
                if (lastwasvalue) {
                    err(source, "syntax error in #if/#elif", .{});
                    failed = true;
                    break :number;
                }
                if (MAX_VALUES <= numvalues) {
                    err(source, "out of value space\n", .{});
                    failed = true;
                    break :number;
                }
                const v = &value_heap[numvalues];
                numvalues += 1;
                if (negativevalue) {
                    // -(int) of the unsigned long
                    const i: i32 = @bitCast(@as(u32, @truncate(t.*.intvalue)));
                    v.intvalue = 0 -% i;
                    v.floatvalue = -t.*.floatvalue;
                } else {
                    v.intvalue = @bitCast(t.*.intvalue);
                    v.floatvalue = t.*.floatvalue;
                }
                v.parentheses = parentheses;
                v.next = null;
                v.prev = lastvalue;
                if (lastvalue) |l| l.next = v else firstvalue = v;
                lastvalue = v;
                lastwasvalue = true;
                negativevalue = false;
            },
            c.TT_PUNCTUATION => punctuation: {
                if (negativevalue) {
                    err(source, "misplaced minus sign in #if/#elif", .{});
                    failed = true;
                    break :punctuation;
                }
                const sub = t.*.subtype;
                if (sub == c.P_PARENTHESESOPEN) {
                    parentheses += 1;
                    break :punctuation;
                } else if (sub == c.P_PARENTHESESCLOSE) {
                    parentheses -= 1;
                    if (parentheses < 0) {
                        err(source, "too many ) in #if/#elsif", .{});
                        failed = true;
                    }
                    break :punctuation;
                }
                if (!integer) {
                    switch (sub) {
                        c.P_BIN_NOT, c.P_MOD, c.P_RSHIFT, c.P_LSHIFT, c.P_BIN_AND, c.P_BIN_OR, c.P_BIN_XOR => {
                            err(source, "illigal operator %s on floating point operands\n", .{text(t)});
                            failed = true;
                            break :punctuation;
                        },
                        else => {},
                    }
                }
                switch (sub) {
                    c.P_LOGIC_NOT, c.P_BIN_NOT => {
                        if (lastwasvalue) {
                            err(source, "! or ~ after value in #if/#elif", .{});
                            failed = true;
                        }
                    },
                    // (which isn't counted as an error)
                    c.P_INC, c.P_DEC => err(source, "++ or -- used in #if/#elif", .{}),
                    c.P_SUB, c.P_MUL, c.P_DIV, c.P_MOD, c.P_ADD, c.P_LOGIC_AND, c.P_LOGIC_OR, c.P_LOGIC_GEQ, c.P_LOGIC_LEQ, c.P_LOGIC_EQ, c.P_LOGIC_UNEQ, c.P_LOGIC_GREATER, c.P_LOGIC_LESS, c.P_RSHIFT, c.P_LSHIFT, c.P_BIN_AND, c.P_BIN_OR, c.P_BIN_XOR, c.P_COLON, c.P_QUESTIONMARK => {
                        if (sub == c.P_SUB and !lastwasvalue) {
                            negativevalue = true;
                        } else if (!lastwasvalue) {
                            err(source, "operator %s after operator in #if/#elif", .{text(t)});
                            failed = true;
                        }
                    },
                    else => {
                        err(source, "invalid operator %s in #if/#elif", .{text(t)});
                        failed = true;
                    },
                }
                if (!failed and !negativevalue) {
                    if (MAX_OPERATORS <= numoperators) {
                        err(source, "out of operator space\n", .{});
                        failed = true;
                        break :punctuation;
                    }
                    const o = &operator_heap[numoperators];
                    numoperators += 1;
                    o.operator = sub;
                    o.priority = operatorPriority(sub);
                    o.parentheses = parentheses;
                    o.next = null;
                    o.prev = lastoperator;
                    if (lastoperator) |l| l.next = o else firstoperator = o;
                    lastoperator = o;
                    lastwasvalue = false;
                }
            },
            else => {
                err(source, "unknown %s in #if/#elif", .{text(t)});
                failed = true;
            },
        }
        if (failed) break;
    }
    if (!failed) {
        if (!lastwasvalue) {
            err(source, "trailing operator in #if/#elif", .{});
            failed = true;
        } else if (parentheses != 0) {
            err(source, "too many ( in #if/#elif", .{});
            failed = true;
        }
    }
    var gotquestmarkvalue = false;
    var questmarkintvalue: c_int = 0;
    var questmarkfloatvalue: f64 = 0;
    while (!failed) {
        const first_o = firstoperator orelse break;
        var v = firstvalue;
        var o = first_o;
        while (o.next) |next| : (o = next) {
            // deeper in parentheses than the next, or as deep and at least as strong
            if (next.parentheses < o.parentheses) break;
            if (o.parentheses == next.parentheses and next.priority <= o.priority) break;
            if (!unary(o.operator)) v = v.?.next;
            if (v == null) {
                err(source, "mising values in #if/#elif", .{});
                failed = true;
                break;
            }
        }
        if (failed) break;
        const v1 = v.?;
        const v2 = v1.next;
        if (v2 == null and !unary(o.operator) and o.operator != c.P_QUESTIONMARK) {
            err(source, "mising values in #if/#elif", .{});
            failed = true;
            break;
        }
        const a = v1.intvalue;
        const fa = v1.floatvalue;
        switch (o.operator) {
            c.P_LOGIC_NOT => {
                v1.intvalue = truth(a == 0);
                v1.floatvalue = ftruth(fa == 0);
            },
            c.P_BIN_NOT => v1.intvalue = ~a,
            c.P_COLON => {
                if (!gotquestmarkvalue) {
                    err(source, ": without ? in #if/#elif", .{});
                    failed = true;
                } else {
                    if (integer) {
                        if (questmarkintvalue == 0) v1.intvalue = v2.?.intvalue;
                    } else {
                        if (questmarkfloatvalue == 0) v1.floatvalue = v2.?.floatvalue;
                    }
                    gotquestmarkvalue = false;
                }
            },
            c.P_QUESTIONMARK => {
                if (gotquestmarkvalue) {
                    err(source, "? after ? in #if/#elif", .{});
                    failed = true;
                } else {
                    questmarkintvalue = @truncate(a);
                    questmarkfloatvalue = fa;
                    gotquestmarkvalue = true;
                }
            },
            else => if (v2) |w| {
                const b = w.intvalue;
                const fb = w.floatvalue;
                switch (o.operator) {
                    c.P_MUL => {
                        v1.intvalue = a *% b;
                        v1.floatvalue = fa * fb;
                    },
                    c.P_DIV => {
                        if (b == 0 or fb == 0) {
                            err(source, "divide by zero in #if/#elif\n", .{});
                            failed = true;
                        } else {
                            v1.intvalue = if (b == -1) 0 -% a else @divTrunc(a, b);
                            v1.floatvalue = fa / fb;
                        }
                    },
                    c.P_MOD => {
                        if (b == 0) {
                            err(source, "divide by zero in #if/#elif\n", .{});
                            failed = true;
                        } else {
                            v1.intvalue = if (b == -1) 0 else @rem(a, b);
                        }
                    },
                    c.P_ADD => {
                        v1.intvalue = a +% b;
                        v1.floatvalue = fa + fb;
                    },
                    c.P_SUB => {
                        v1.intvalue = a -% b;
                        v1.floatvalue = fa - fb;
                    },
                    c.P_LOGIC_AND => {
                        v1.intvalue = truth(a != 0 and b != 0);
                        v1.floatvalue = ftruth(fa != 0 and fb != 0);
                    },
                    c.P_LOGIC_OR => {
                        v1.intvalue = truth(a != 0 or b != 0);
                        v1.floatvalue = ftruth(fa != 0 or fb != 0);
                    },
                    c.P_LOGIC_GEQ => {
                        v1.intvalue = truth(b <= a);
                        v1.floatvalue = ftruth(fb <= fa);
                    },
                    c.P_LOGIC_LEQ => {
                        v1.intvalue = truth(a <= b);
                        v1.floatvalue = ftruth(fa <= fb);
                    },
                    c.P_LOGIC_EQ => {
                        v1.intvalue = truth(a == b);
                        v1.floatvalue = ftruth(fa == fb);
                    },
                    c.P_LOGIC_UNEQ => {
                        v1.intvalue = truth(a != b);
                        v1.floatvalue = ftruth(fa != fb);
                    },
                    c.P_LOGIC_GREATER => {
                        v1.intvalue = truth(b < a);
                        v1.floatvalue = ftruth(fb < fa);
                    },
                    c.P_LOGIC_LESS => {
                        v1.intvalue = truth(a < b);
                        v1.floatvalue = ftruth(fa < fb);
                    },
                    c.P_RSHIFT => v1.intvalue = a >> shiftOf(b),
                    c.P_LSHIFT => v1.intvalue = @bitCast(@as(c_ulong, @bitCast(a)) << shiftOf(b)),
                    c.P_BIN_AND => v1.intvalue = a & b,
                    c.P_BIN_OR => v1.intvalue = a | b,
                    c.P_BIN_XOR => v1.intvalue = a ^ b,
                    else => {},
                }
            },
        }
        if (failed) break;
        if (!unary(o.operator)) {
            // the second value goes (with ?, the first)
            var gone = v1;
            if (o.operator != c.P_QUESTIONMARK) gone = v1.next.?;
            if (gone.prev) |p| p.next = gone.next else firstvalue = gone.next;
            if (gone.next) |n| n.prev = gone.prev else lastvalue = gone.prev;
        }
        if (o.prev) |p| p.next = o.next else firstoperator = o.next;
        if (o.next) |n| n.prev = o.prev else lastoperator = o.prev;
    }
    if (firstvalue) |v| {
        if (intvalue) |p| p.* = v.intvalue;
        if (floatvalue) |p| p.* = v.floatvalue;
    }
    if (!failed) return true;
    if (intvalue) |p| p.* = 0;
    if (floatvalue) |p| p.* = 0;
    return false;
}

/// The tokens to evaluate, up to the end of the line (#if) or the ) ($eval),
/// with the macros in them expanded
fn evaluate(source: *Source, intvalue: ?*c_long, floatvalue: ?*f64, integer: bool, comptime dollar: bool) bool {
    if (intvalue) |p| p.* = 0;
    if (floatvalue) |p| p.* = 0;
    var token: Token = undefined;
    if (dollar) {
        // (the ( isn't looked at)
        if (!readSourceToken(source, &token)) {
            err(source, "no leading ( after $evalint/$evalfloat", .{});
            return false;
        }
        if (!readSourceToken(source, &token)) {
            err(source, "nothing to evaluate", .{});
            return false;
        }
    } else if (PC_ReadLine(source, &token) == 0) {
        err(source, "no value after #if/#elif", .{});
        return false;
    }
    var first: TokenPtr = null;
    // (the C left the tokens when it couldn't evaluate them)
    defer freeList(first);
    var last: TokenPtr = null;
    var defined = false;
    var indent: c_int = 1;
    while (true) {
        if (token.type == c.TT_NAME) {
            if (defined) {
                defined = false;
                append(&first, &last, copyToken(&token));
            } else if (is(&token.string, "defined")) {
                defined = true;
                append(&first, &last, copyToken(&token));
            } else {
                const define = findHashedDefine(source.definehash, &token.string) orelse {
                    err(source, "can't evaluate %s, not defined", .{text(&token)});
                    return false;
                };
                if (!expandDefineIntoSource(source, &token, define)) return false;
            }
        } else if (token.type == c.TT_NUMBER or token.type == c.TT_PUNCTUATION) {
            if (dollar) {
                if (token.string[0] == '(') {
                    indent += 1;
                } else if (token.string[0] == ')') indent -= 1;
                if (indent <= 0) break;
            }
            append(&first, &last, copyToken(&token));
        } else {
            err(source, "can't evaluate %s", .{text(&token)});
            return false;
        }
        const more = if (dollar) readSourceToken(source, &token) else PC_ReadLine(source, &token) != 0;
        if (!more) break;
    }
    return evaluateTokens(source, first, intvalue, floatvalue, integer);
}

fn directiveElif(source: *Source) bool {
    var t: c_int = undefined;
    var skip: c_int = undefined;
    popIndent(source, &t, &skip);
    if (t == 0 or t == c.INDENT_ELSE) {
        err(source, "misplaced #elif", .{});
        return false;
    }
    var value: c_long = undefined;
    if (!evaluate(source, &value, null, true, false)) return false;
    pushIndent(source, c.INDENT_ELIF, value == 0);
    return true;
}

fn directiveIf(source: *Source) bool {
    var value: c_long = undefined;
    if (!evaluate(source, &value, null, true, false)) return false;
    pushIndent(source, c.INDENT_IF, value == 0);
    return true;
}

fn directiveError(source: *Source) bool {
    var token: Token = undefined;
    token.string[0] = 0;
    _ = readSourceToken(source, &token);
    err(source, "#error directive: %s", .{text(&token)});
    return false;
}

fn directivePragma(source: *Source) bool {
    warn(source, "#pragma directive not supported", .{});
    var token: Token = undefined;
    while (PC_ReadLine(source, &token) != 0) {}
    return true;
}

/// A token made where the script is now
fn madeToken(source: *Source) Token {
    var token = std.mem.zeroes(Token);
    token.line = source.scriptstack.*.line;
    token.whitespace_p = source.scriptstack.*.script_p;
    token.endwhitespace_p = source.scriptstack.*.script_p;
    token.linescrossed = 0;
    return token;
}

fn unreadSignToken(source: *Source) void {
    var token = madeToken(source);
    token.string[0] = '-';
    token.string[1] = 0;
    token.type = c.TT_PUNCTUATION;
    token.subtype = c.P_SUB;
    unreadSourceToken(source, &token);
}

/// abs() of the int that C's abs took of the long
fn absInt(value: c_long) i32 {
    const i: i32 = @truncate(value);
    return if (i == std.math.minInt(i32)) i else cast(i32, @abs(i));
}

/// The value as a number token, and a - before it if it is negative
fn unreadInteger(source: *Source, value: c_long, dollar: bool) void {
    var token = madeToken(source);
    const a = absInt(value);
    _ = snprintf(&token.string, MAX_TOKEN, "%d", a);
    token.type = c.TT_NUMBER;
    token.subtype = c.TT_INTEGER | c.TT_LONG | c.TT_DECIMAL;
    if (dollar) {
        token.intvalue = @bitCast(value);
        token.floatvalue = cast(f64, value);
    } else {
        token.intvalue = @bitCast(@as(c_long, a));
        token.floatvalue = cast(f64, a);
    }
    unreadSourceToken(source, &token);
    if (value < 0) unreadSignToken(source);
}

fn unreadFloat(source: *Source, value: f64, dollar: bool) void {
    var token = madeToken(source);
    _ = snprintf(&token.string, MAX_TOKEN, "%1.2f", @abs(value));
    token.type = c.TT_NUMBER;
    token.subtype = c.TT_FLOAT | c.TT_LONG | c.TT_DECIMAL;
    if (dollar) {
        token.intvalue = script.ulongOf(value);
        token.floatvalue = value;
    } else {
        token.intvalue = script.ulongOf(@abs(value));
        token.floatvalue = @abs(value);
    }
    unreadSourceToken(source, &token);
    if (value < 0) unreadSignToken(source);
}

fn directiveEval(source: *Source) bool {
    var value: c_long = undefined;
    if (!evaluate(source, &value, null, true, false)) return false;
    unreadInteger(source, value, false);
    return true;
}

fn directiveEvalFloat(source: *Source) bool {
    var value: f64 = undefined;
    if (!evaluate(source, null, &value, false, false)) return false;
    unreadFloat(source, value, false);
    return true;
}

fn readDirective(source: *Source) bool {
    var token: Token = undefined;
    if (!readSourceToken(source, &token)) {
        err(source, "found # without name", .{});
        return false;
    }
    if (0 < token.linescrossed) {
        unreadSourceToken(source, &token);
        err(source, "found # at end of line", .{});
        return false;
    }
    if (token.type == c.TT_NAME) {
        const name = str(&token.string);
        const directives = [_]struct { []const u8, *const fn (*Source) bool }{
            .{ "if", directiveIf },
            .{ "ifdef", ifdef },
            .{ "ifndef", ifndef },
            .{ "elif", directiveElif },
            .{ "else", directiveElse },
            .{ "endif", directiveEndif },
            .{ "include", directiveInclude },
            .{ "define", directiveDefine },
            .{ "undef", directiveUndef },
            .{ "line", directiveLine },
            .{ "error", directiveError },
            .{ "pragma", directivePragma },
            .{ "eval", directiveEval },
            .{ "evalfloat", directiveEvalFloat },
        };
        for (directives) |d| {
            if (std.mem.eql(u8, d[0], name)) return d[1](source);
        }
    }
    err(source, "unknown precompiler directive %s", .{text(&token)});
    return false;
}

fn ifdef(source: *Source) bool {
    return directiveIfDef(source, c.INDENT_IFDEF);
}

fn ifndef(source: *Source) bool {
    return directiveIfDef(source, c.INDENT_IFNDEF);
}

fn directiveLine(source: *Source) bool {
    err(source, "#line directive not supported", .{});
    return false;
}

fn readDollarDirective(source: *Source) bool {
    var token: Token = undefined;
    if (!readSourceToken(source, &token)) {
        err(source, "found $ without name", .{});
        return false;
    }
    if (0 < token.linescrossed) {
        unreadSourceToken(source, &token);
        err(source, "found $ at end of line", .{});
        return false;
    }
    if (token.type == c.TT_NAME) {
        if (is(&token.string, "evalint")) {
            var value: c_long = undefined;
            if (!evaluate(source, &value, null, true, true)) return false;
            unreadInteger(source, value, true);
            return true;
        }
        if (is(&token.string, "evalfloat")) {
            var value: f64 = undefined;
            if (!evaluate(source, null, &value, false, true)) return false;
            unreadFloat(source, value, true);
            return true;
        }
    }
    unreadSourceToken(source, &token);
    err(source, "unknown precompiler directive %s", .{text(&token)});
    return false;
}

export fn PC_ReadToken(source: *Source, token: *Token) c_int {
    while (true) {
        if (!readSourceToken(source, token)) return 0;
        if (token.type == c.TT_PUNCTUATION and token.string[0] == '#') {
            if (!readDirective(source)) return 0;
            continue;
        }
        if (token.type == c.TT_PUNCTUATION and token.string[0] == '$') {
            if (!readDollarDirective(source)) return 0;
            continue;
        }
        // strings one after the other are one, with the macros between them expanded
        if (token.type == c.TT_STRING) {
            var newtoken: Token = undefined;
            if (PC_ReadToken(source, &newtoken) != 0) {
                if (newtoken.type == c.TT_STRING) {
                    const len = str(&token.string).len - 1;
                    token.string[len] = 0;
                    const more = str(@as([*c]u8, &newtoken.string) + 1);
                    if (MAX_TOKEN <= len + more.len + 1) {
                        err(source, "string longer than MAX_TOKEN %d\n", .{@as(c_int, MAX_TOKEN)});
                        return 0;
                    }
                    @memcpy(token.string[len..][0 .. more.len + 1], newtoken.string[1 .. more.len + 2]);
                } else {
                    unreadSourceToken(source, &newtoken);
                }
            }
        }
        if (source.skip != 0) continue;
        if (token.type == c.TT_NAME) {
            if (findHashedDefine(source.definehash, &token.string)) |define| {
                if (!expandDefineIntoSource(source, token, define)) return 0;
                continue;
            }
        }
        source.token = token.*;
        return 1;
    }
}

export fn PC_ExpectTokenString(source: *Source, string: [*c]u8) c_int {
    var token: Token = undefined;
    if (PC_ReadToken(source, &token) == 0) {
        err(source, "couldn't find expected %s", .{string});
        return 0;
    }
    if (!same(&token.string, string)) {
        err(source, "expected %s, found %s", .{ string, text(&token) });
        return 0;
    }
    return 1;
}

export fn PC_ExpectTokenType(source: *Source, @"type": c_int, subtype: c_int, token: *Token) c_int {
    if (PC_ReadToken(source, token) == 0) {
        err(source, "couldn't read expected token", .{});
        return 0;
    }
    if (token.type != @"type") {
        err(source, "expected a %s, found %s", .{ script.typeName(@"type"), text(token) });
        return 0;
    }
    if (token.type == c.TT_NUMBER) {
        if (token.subtype & subtype != subtype) {
            var buf: [64]u8 = undefined;
            err(source, "expected %s, found %s", .{ script.numberKindName(subtype, &buf), text(token) });
            return 0;
        }
    } else if (token.type == c.TT_PUNCTUATION) {
        if (token.subtype != subtype) {
            err(source, "found %s", .{text(token)});
            return 0;
        }
    }
    return 1;
}

export fn PC_ExpectAnyToken(source: *Source, token: *Token) c_int {
    if (PC_ReadToken(source, token) == 0) {
        err(source, "couldn't read expected token", .{});
        return 0;
    }
    return 1;
}

export fn PC_CheckTokenString(source: *Source, string: [*c]u8) c_int {
    var tok: Token = undefined;
    if (PC_ReadToken(source, &tok) == 0) return 0;
    if (same(&tok.string, string)) return 1;
    unreadSourceToken(source, &tok);
    return 0;
}

export fn PC_CheckTokenType(source: *Source, @"type": c_int, subtype: c_int, token: *Token) c_int {
    var tok: Token = undefined;
    if (PC_ReadToken(source, &tok) == 0) return 0;
    if (tok.type == @"type" and tok.subtype & subtype == subtype) {
        token.* = tok;
        return 1;
    }
    unreadSourceToken(source, &tok);
    return 0;
}

export fn PC_SkipUntilString(source: *Source, string: [*c]u8) c_int {
    var token: Token = undefined;
    while (PC_ReadToken(source, &token) != 0) {
        if (same(&token.string, string)) return 1;
    }
    return 0;
}

export fn PC_UnreadLastToken(source: *Source) void {
    unreadSourceToken(source, &source.token);
}

export fn PC_UnreadToken(source: *Source, token: *Token) void {
    unreadSourceToken(source, token);
}

export fn PC_SetIncludePath(source: *Source, path: [*c]u8) void {
    c.Q_strncpyz(&source.includepath, path, MAX_PATH + 1);
    const len = str(&source.includepath).len;
    if (len == 0 or (source.includepath[len - 1] != '\\' and source.includepath[len - 1] != '/')) {
        source.includepath[len] = separator;
        source.includepath[len + 1] = 0;
    }
}

export fn PC_SetPunctuations(source: *Source, p: [*c]c.punctuation_t) void {
    source.punctuations = p;
}

fn newSource(s: *c.script_t, name: [*c]const u8) *Source {
    s.next = null;
    const source = script.memory(Source, c.GetMemory(@sizeOf(Source)));
    source.* = std.mem.zeroes(Source);
    // (as strncpy to MAX_PATH chars)
    const n = @min(str(name).len, MAX_PATH);
    @memcpy(source.filename[0..n], name[0..n]);
    source.scriptstack = s;
    source.definehash = newHash();
    addGlobalDefinesToSource(source);
    return source;
}

export fn LoadSourceFile(filename: [*c]const u8) ?*Source {
    const s = c.LoadScriptFile(filename) orelse return null;
    return newSource(s, filename);
}

export fn LoadSourceMemory(ptr: [*c]u8, length: c_int, name: [*c]u8) ?*Source {
    const s = c.LoadScriptMemory(ptr, length, name) orelse return null;
    return newSource(s, name);
}

export fn FreeSource(source: *Source) void {
    while (source.scriptstack != null) {
        const s = source.scriptstack;
        source.scriptstack = s.*.next;
        c.FreeScript(s);
    }
    freeList(source.tokens);
    source.tokens = null;
    for (source.definehash[0..DEFINEHASHSIZE]) |*chain| {
        while (chain.* != null) {
            const define = chain.*;
            chain.* = define.*.hashnext;
            freeDefine(define);
        }
    }
    while (source.indentstack != null) {
        const indent = source.indentstack;
        source.indentstack = indent.*.next;
        c.FreeMemory(indent);
    }
    if (source.definehash != null) c.FreeMemory(@ptrCast(source.definehash));
    c.FreeMemory(source);
}

export fn PC_LoadSourceHandle(filename: [*c]const u8) c_int {
    var i: usize = 1;
    while (i < MAX_SOURCEFILES) : (i += 1) {
        if (sourceFiles[i] == null) break;
    }
    if (MAX_SOURCEFILES <= i) return 0;
    c.PS_SetBaseFolder(@constCast(""));
    const source = LoadSourceFile(filename) orelse return 0;
    sourceFiles[i] = source;
    return cast(c_int, i);
}

fn handleSource(handle: c_int) ?*Source {
    if (handle < 1 or MAX_SOURCEFILES <= handle) return null;
    return sourceFiles[cast(usize, handle)];
}

export fn PC_FreeSourceHandle(handle: c_int) c_int {
    const source = handleSource(handle) orelse return 0;
    FreeSource(source);
    sourceFiles[cast(usize, handle)] = null;
    return 1;
}

export fn PC_ReadTokenHandle(handle: c_int, pc_token: *c.pc_token_t) c_int {
    const source = handleSource(handle) orelse return 0;
    // (zeroed: at the end the C copied its stack)
    var token: Token = std.mem.zeroes(Token);
    const ret = PC_ReadToken(source, &token);
    // (bounded: a name too long left a token of MAX_TOKEN chars without its
    // zero, which the C copied on past the end of the caller's token)
    const n = std.mem.indexOfScalar(u8, token.string[0 .. MAX_TOKEN - 1], 0) orelse MAX_TOKEN - 1;
    @memcpy(pc_token.string[0..n], token.string[0..n]);
    pc_token.string[n] = 0;
    pc_token.type = token.type;
    pc_token.subtype = token.subtype;
    pc_token.intvalue = @truncate(@as(c_long, @bitCast(token.intvalue)));
    pc_token.floatvalue = cast(f32, token.floatvalue);
    if (pc_token.type == c.TT_STRING) c.StripDoubleQuotes(&pc_token.string);
    return ret;
}

export fn PC_SourceFileAndLine(handle: c_int, filename: [*c]u8, line: *c_int) c_int {
    const source = handleSource(handle) orelse return 0;
    const s = str(&source.filename);
    @memcpy(filename[0 .. s.len + 1], source.filename[0 .. s.len + 1]);
    line.* = if (source.scriptstack != null) source.scriptstack.*.line else 0;
    return 1;
}

export fn PC_SetBaseFolder(path: [*c]u8) void {
    c.PS_SetBaseFolder(path);
}

export fn PC_CheckOpenSourceHandles() void {
    for (sourceFiles[1..]) |source| {
        if (source != null) c.botimport.Print.?(c.PRT_ERROR, @constCast("file %s still open in precompiler\n"), @as([*c]u8, &source.*.scriptstack.*.filename));
    }
}
