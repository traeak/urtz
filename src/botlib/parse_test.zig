//! The bot library's script parser (script.zig, precomp.zig) vs. the C it
//! replaced (code/botlib/l_script.c and l_precomp.c, through
//! test/botparse_ref.c): random scripts and include files, read by each side
//! through the menus' handles, through a source's calls and through a
//! script's, with the same calls in the same order.  What each side gives
//! back, prints, opens and allocates is logged and must be the same.
//!
//! What either leaves allocated fails the test too.
//!
//! BOT_PARSE_FUZZ=n: n random programs (3000).  BOT_CORPUS=dir with
//! BOT_CORPUS_LIST=file (one path under dir a line): those files read by both,
//! the menus through the handles and botfiles/ as the bot library reads them.
//! BOT_PARSE_BENCH=1 times both on the corpus.
//!
//! To look into a difference (`zig build botlib-parse-test-bin` puts the
//! test in zig-out/bin as botparse-test): BOT_PARSE_TRACE=1 prints each
//! program's number and seed; BOT_PARSE_DUMP=dir writes both logs of the one
//! that differs to dir/c.log and dir/zig.log; BOT_PARSE_ONE=n runs program n
//! alone on the side BOT_PARSE_SIDE (c or zig), after those before it on both
//! with BOT_PARSE_UPTO=1; BOT_PARSE_ECHO=1 prints the log as it goes, with the
//! addresses of the blocks; BOT_PARSE_CALL=k and BOT_PARSE_COUNTS=1 for the
//! lengths' and the corpus' tests: only the k-th macro call, and the tokens of
//! each file.
const std = @import("std");
const c = @import("botlib_c");
comptime {
    _ = @import("script.zig");
    _ = @import("precomp.zig");
}

const testing = std.testing;
const gpa = testing.allocator;
const Token = c.token_t;

extern fn u_start() void;
extern fn u_log(fmt: [*:0]const u8, ...) void;
extern fn u_log_text(len: *usize) [*]const u8;
extern fn u_log_clear() void;
extern fn u_log_quiet(off: c_int) void;
extern fn u_side(side: c_int) void;
extern fn u_blocks() c_long;
extern fn u_files_clear() void;
extern fn u_file_add(name: [*:0]const u8, data: [*]const u8, len: c_int) void;
extern fn u_folder(path: [*:0]const u8) void;

/// Either side, with the same names
fn Side(comptime prefix: []const u8) type {
    const F = struct {
        fn f(comptime name: []const u8, comptime T: type) *const T {
            return @extern(*const T, .{ .name = prefix ++ name });
        }
    };
    const S = [*c]c.script_t;
    const R = [*c]c.source_t;
    const T = [*c]Token;
    const s = [*c]u8;
    return struct {
        // the script's
        const readToken = F.f("PS_ReadToken", fn (S, T) callconv(.c) c_int);
        const expectString = F.f("PS_ExpectTokenString", fn (S, s) callconv(.c) c_int);
        const expectType = F.f("PS_ExpectTokenType", fn (S, c_int, c_int, T) callconv(.c) c_int);
        const expectAny = F.f("PS_ExpectAnyToken", fn (S, T) callconv(.c) c_int);
        const checkString = F.f("PS_CheckTokenString", fn (S, s) callconv(.c) c_int);
        const checkType = F.f("PS_CheckTokenType", fn (S, c_int, c_int, T) callconv(.c) c_int);
        const skipUntil = F.f("PS_SkipUntilString", fn (S, s) callconv(.c) c_int);
        const unreadLast = F.f("PS_UnreadLastToken", fn (S) callconv(.c) void);
        const unread = F.f("PS_UnreadToken", fn (S, T) callconv(.c) void);
        const nextWhite = F.f("PS_NextWhiteSpaceChar", fn (S) callconv(.c) u8);
        const stripDouble = F.f("StripDoubleQuotes", fn (s) callconv(.c) void);
        const stripSingle = F.f("StripSingleQuotes", fn (s) callconv(.c) void);
        const signedInt = F.f("ReadSignedInt", fn (S) callconv(.c) c_long);
        const signedFloat = F.f("ReadSignedFloat", fn (S) callconv(.c) f64);
        const setPunctuations = F.f("SetScriptPunctuations", fn (S, [*c]c.punctuation_t) callconv(.c) void);
        const setFlags = F.f("SetScriptFlags", fn (S, c_int) callconv(.c) void);
        const getFlags = F.f("GetScriptFlags", fn (S) callconv(.c) c_int);
        const reset = F.f("ResetScript", fn (S) callconv(.c) void);
        const endOf = F.f("EndOfScript", fn (S) callconv(.c) c_int);
        const punctuationFromNum = F.f("PunctuationFromNum", fn (S, c_int) callconv(.c) [*c]const u8);
        const loadScriptFile = F.f("LoadScriptFile", fn ([*c]const u8) callconv(.c) S);
        const loadScriptMemory = F.f("LoadScriptMemory", fn (s, c_int, s) callconv(.c) S);
        const freeScript = F.f("FreeScript", fn (S) callconv(.c) void);
        const setBaseFolder = F.f("PS_SetBaseFolder", fn (s) callconv(.c) void);
        // the source's
        const pcRead = F.f("PC_ReadToken", fn (R, T) callconv(.c) c_int);
        const pcExpectString = F.f("PC_ExpectTokenString", fn (R, s) callconv(.c) c_int);
        const pcExpectType = F.f("PC_ExpectTokenType", fn (R, c_int, c_int, T) callconv(.c) c_int);
        const pcExpectAny = F.f("PC_ExpectAnyToken", fn (R, T) callconv(.c) c_int);
        const pcCheckString = F.f("PC_CheckTokenString", fn (R, s) callconv(.c) c_int);
        const pcCheckType = F.f("PC_CheckTokenType", fn (R, c_int, c_int, T) callconv(.c) c_int);
        const pcSkipUntil = F.f("PC_SkipUntilString", fn (R, s) callconv(.c) c_int);
        const pcUnreadLast = F.f("PC_UnreadLastToken", fn (R) callconv(.c) void);
        const pcUnread = F.f("PC_UnreadToken", fn (R, T) callconv(.c) void);
        const pcReadLine = F.f("PC_ReadLine", fn (R, T) callconv(.c) c_int);
        const pcWhiteBefore = F.f("PC_WhiteSpaceBeforeToken", fn (T) callconv(.c) c_int);
        const pcAddDefine = F.f("PC_AddDefine", fn (R, s) callconv(.c) c_int);
        const pcAddGlobal = F.f("PC_AddGlobalDefine", fn (s) callconv(.c) c_int);
        const pcRemoveGlobal = F.f("PC_RemoveGlobalDefine", fn (s) callconv(.c) c_int);
        const pcRemoveAllGlobal = F.f("PC_RemoveAllGlobalDefines", fn () callconv(.c) void);
        const pcAddBuiltins = F.f("PC_AddBuiltinDefines", fn (R) callconv(.c) void);
        const pcSetIncludePath = F.f("PC_SetIncludePath", fn (R, s) callconv(.c) void);
        const pcSetBaseFolder = F.f("PC_SetBaseFolder", fn (s) callconv(.c) void);
        const loadSourceFile = F.f("LoadSourceFile", fn ([*c]const u8) callconv(.c) R);
        const loadSourceMemory = F.f("LoadSourceMemory", fn (s, c_int, s) callconv(.c) R);
        const freeSource = F.f("FreeSource", fn (R) callconv(.c) void);
        const loadHandle = F.f("PC_LoadSourceHandle", fn ([*c]const u8) callconv(.c) c_int);
        const freeHandle = F.f("PC_FreeSourceHandle", fn (c_int) callconv(.c) c_int);
        const readHandle = F.f("PC_ReadTokenHandle", fn (c_int, [*c]c.pc_token_t) callconv(.c) c_int);
        const fileAndLine = F.f("PC_SourceFileAndLine", fn (c_int, s, *c_int) callconv(.c) c_int);
        const checkOpen = F.f("PC_CheckOpenSourceHandles", fn () callconv(.c) void);
    };
}
const C = Side("ref_");
const Z = Side("");

// ---- the log ----------------------------------------------------------------

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [4200]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(&buf, fmt ++ "\n", args, 0) catch return;
    u_log("%s", line.ptr);
}

/// A token's text with what isn't printable as \xx
fn Shown(comptime n: usize) type {
    return struct {
        bytes: []const u8,
        pub fn format(self: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            for (self.bytes[0..@min(self.bytes.len, n)]) |b| {
                if (b < ' ' or 127 <= b or b == '\\') try w.print("\\{x:0>2}", .{b}) else try w.writeByte(b);
            }
        }
    };
}

fn shown(s: anytype) Shown(1100) {
    const T = @TypeOf(s);
    if (T == *[1024]u8 or T == *const [1024]u8) return .{ .bytes = std.mem.sliceTo(s, 0) };
    return .{ .bytes = std.mem.span(@as([*:0]const u8, @ptrCast(s))) };
}

fn white(p: [*c]const u8, q: [*c]const u8) i64 {
    if (p == null or q == null) return -1 - @as(i64, @intFromBool(p == null)) - 2 * @as(i64, @intFromBool(q == null));
    return @as(i64, @intCast(@intFromPtr(q))) - @as(i64, @intCast(@intFromPtr(p)));
}

fn logToken(what: []const u8, r: c_int, t: *const Token) void {
    log("{s} {d}: '{f}' {d} {x} {d} {x} {d} {d} {d}", .{ what, r, shown(&t.string), t.type, t.subtype, t.intvalue, @as(u64, @bitCast(t.floatvalue)), t.line, t.linescrossed, white(t.whitespace_p, t.endwhitespace_p) });
}

fn logScript(s: [*c]c.script_t) void {
    log("script at {d} line {d} last {d} avail {d} len {d}", .{ white(s.*.buffer, s.*.script_p), s.*.line, s.*.lastline, s.*.tokenavailable, s.*.length });
}

// ---- random scripts ---------------------------------------------------------

fn pick(r: std.Random, n: usize) usize {
    return r.uintLessThan(usize, n);
}

fn chance(r: std.Random, n: usize) bool {
    return pick(r, n) == 0;
}

fn oneOf(r: std.Random, list: []const []const u8) []const u8 {
    return list[pick(r, list.len)];
}

const names = [_][]const u8{ "A", "B", "C", "FOO", "BAR", "X1", "_y", "defined", "F", "G", "H", "__LINE__", "__FILE__", "__DATE__", "__TIME__", "evalint", "evalfloat", "if", "define", "MAX", "menuDef", "itemDef" };
const numbers = [_][]const u8{ "0", "1", "2", "7", "10", "017", "08", "0x1A", "0xAF", "0x1Af", "0xFF", "0x", "0b101", "0B11", "0b", "1.5", ".5", "1.", "1.2.3", "3.25f", "12L", "12UL", "7u", "1.5L", "1.5u", "99999999999999999999", "18446744073709551615", "4294967296", "2147483648", "0x7fffffffffffffff", "0x8000000000000000", "1.00000000000000000000000000000000000000000000000000000000000000000001", "000", "9e5", "123456789012345678901234567890.5" };
const puncts = [_][]const u8{ ">>=", "<<=", "...", "##", "&&", "||", ">=", "<=", "==", "!=", "*=", "/=", "%=", "+=", "-=", "++", "--", "&=", "|=", "^=", ">>", "<<", "->", "::", ".*", "*", "/", "%", "+", "-", "=", "&", "|", "^", "~", "!", ">", "<", ".", ",", ";", ":", "?", "(", ")", "{", "}", "[", "]", "\\", "#", "$", "@", "\x60" };
const exprs = [_][]const u8{ "+", "-", "*", "/", "%", "<<", ">>", "&", "|", "^", "~", "!", "&&", "||", "==", "!=", "<", ">", "<=", ">=", "?", ":", "(", ")", "(", ")", "++", "defined", "defined A", "defined(B)", "defined(", "A", "FOO", "\"s\"", "1.5", ",", "0x7fffffffffffffff", "-1", "64", "65", "-9223372036854775807 - 1" };

fn genName(r: std.Random, out: *std.ArrayList(u8)) !void {
    if (chance(r, 300)) {
        const n = 1000 + pick(r, 40);
        for (0..n) |_| try out.append(gpa, 'a' + @as(u8, @intCast(pick(r, 26))));
        return;
    }
    if (chance(r, 4)) {
        const n = 1 + pick(r, 8);
        for (0..n) |i| try out.append(gpa, if (i != 0 and chance(r, 4)) '0' + @as(u8, @intCast(pick(r, 10))) else 'a' + @as(u8, @intCast(pick(r, 26))));
        return;
    }
    try out.appendSlice(gpa, oneOf(r, &names));
}

fn genString(r: std.Random, out: *std.ArrayList(u8), quote: u8) !void {
    try out.append(gpa, quote);
    const n = if (chance(r, 150)) 1000 + pick(r, 40) else pick(r, 12);
    for (0..n) |_| {
        switch (pick(r, 14)) {
            0 => try out.appendSlice(gpa, oneOf(r, &.{ "\\n", "\\t", "\\\\", "\\\"", "\\'", "\\?", "\\a", "\\v", "\\x41", "\\x4142", "\\xzz", "\\x", "\\65", "\\999", "\\0", "\\q", "\\1234567890123" })),
            1 => if (chance(r, 20)) try out.append(gpa, '\n') else try out.append(gpa, ' '),
            2 => try out.append(gpa, 0x80 + @as(u8, @intCast(pick(r, 128)))),
            3 => if (chance(r, 3)) try out.append(gpa, quote),
            else => try out.append(gpa, ' ' + 1 + @as(u8, @intCast(pick(r, 94)))),
        }
    }
    if (!chance(r, 40)) try out.append(gpa, quote);
}

fn genExpr(r: std.Random, out: *std.ArrayList(u8)) !void {
    const n = 1 + pick(r, 9);
    for (0..n) |_| {
        try out.append(gpa, ' ');
        if (chance(r, 2)) try out.appendSlice(gpa, oneOf(r, &numbers)) else try out.appendSlice(gpa, oneOf(r, &exprs));
    }
}

fn genDirective(r: std.Random, out: *std.ArrayList(u8), files: []const []const u8) !void {
    try out.appendSlice(gpa, if (chance(r, 10)) "\n  #  " else "\n#");
    switch (pick(r, 20)) {
        0, 1, 2 => {
            try out.appendSlice(gpa, "define ");
            if (!chance(r, 30)) try genName(r, out);
            if (chance(r, 2)) {
                if (chance(r, 8)) try out.append(gpa, ' ');
                if (chance(r, 3)) {
                    // F(a) #a, G(a,b) a ## b and the like
                    try out.appendSlice(gpa, oneOf(r, &.{ "(a) #a", "(a) # a", "(a,b) a ## b", "(a,b) #a #b", "(a) \"x\" #a", "(a,b) #a ## #b" }));
                    return out.append(gpa, '\n');
                }
                try out.append(gpa, '(');
                const np = pick(r, 4);
                for (0..np) |i| {
                    if (i != 0) try out.append(gpa, ',');
                    try out.appendSlice(gpa, oneOf(r, &.{ "a", "b", "c", "a", "1", "" }));
                }
                if (!chance(r, 20)) try out.append(gpa, ')');
            }
            const nb = pick(r, 7);
            for (0..nb) |_| {
                try out.append(gpa, ' ');
                switch (pick(r, 8)) {
                    0 => try out.appendSlice(gpa, oneOf(r, &.{ "#a", "# b", "#c", "#", "##", "a ## b", "a##1", "\"x\" ## \"y\"", "b ## \"s\"" })),
                    1 => try out.appendSlice(gpa, oneOf(r, &.{ "a", "b", "c" })),
                    2 => try out.appendSlice(gpa, oneOf(r, &numbers)),
                    3 => try genString(r, out, '"'),
                    4 => try out.appendSlice(gpa, "\\\n"),
                    else => try genName(r, out),
                }
            }
        },
        3 => {
            try out.appendSlice(gpa, "undef ");
            try genName(r, out);
        },
        4, 5 => {
            try out.appendSlice(gpa, oneOf(r, &.{ "ifdef ", "ifndef " }));
            if (!chance(r, 20)) try genName(r, out);
        },
        6, 7 => {
            try out.appendSlice(gpa, oneOf(r, &.{ "if", "elif" }));
            try genExpr(r, out);
        },
        8, 9 => try out.appendSlice(gpa, oneOf(r, &.{ "else", "endif", "endif", "else junk" })),
        10, 11 => {
            try out.appendSlice(gpa, "include ");
            switch (pick(r, 5)) {
                0 => try out.appendSlice(gpa, "<"),
                1 => try out.appendSlice(gpa, "\"missing.h\""),
                2 => {
                    try out.append(gpa, '<');
                    if (files.len != 0) try out.appendSlice(gpa, oneOf(r, files));
                    if (!chance(r, 6)) try out.append(gpa, '>');
                },
                3 => if (chance(r, 3)) {
                    try out.append(gpa, '"');
                    for (0..70 + pick(r, 1000)) |_| try out.append(gpa, 'p');
                    try out.append(gpa, '"');
                },
                else => {
                    try out.append(gpa, '"');
                    if (chance(r, 6)) try out.appendSlice(gpa, "sub//");
                    if (files.len != 0) try out.appendSlice(gpa, oneOf(r, files));
                    try out.append(gpa, '"');
                },
            }
        },
        12, 13 => {
            try out.appendSlice(gpa, oneOf(r, &.{ "eval", "evalfloat" }));
            try genExpr(r, out);
        },
        14 => try out.appendSlice(gpa, oneOf(r, &.{ "error stop", "error", "pragma once x y", "line 3", "bogus", "1", "\"s\"" })),
        else => try out.appendSlice(gpa, oneOf(r, &.{ "endif", "else", "ifdef A", "ifndef B", "if 0", "if 1", "if defined" })),
    }
    try out.append(gpa, '\n');
}

fn genText(r: std.Random, out: *std.ArrayList(u8), files: []const []const u8) !void {
    const n = 1 + pick(r, 60);
    for (0..n) |_| {
        switch (pick(r, 24)) {
            0, 1, 2 => try genName(r, out),
            3, 4 => try out.appendSlice(gpa, oneOf(r, &numbers)),
            5, 6 => try genString(r, out, '"'),
            7 => try genString(r, out, '\''),
            8, 9, 10 => try out.appendSlice(gpa, oneOf(r, &puncts)),
            11, 12, 13 => try out.appendSlice(gpa, oneOf(r, &.{ " ", " ", "\t", "\n", "\r\n", "\n\n", "// note\n", "/* a\nb */", "/**/", "/*", "//", "\\\n", "\x01", "\x7f" })),
            14 => try out.append(gpa, 0x80 + @as(u8, @intCast(pick(r, 128)))),
            15, 16, 17 => try genDirective(r, out, files),
            18 => {
                try out.appendSlice(gpa, oneOf(r, &.{ "F(", "G(", "FOO(", "A(", "H (" }));
                const na = pick(r, 4);
                for (0..na) |i| {
                    if (i != 0) try out.append(gpa, ',');
                    if (chance(r, 12)) {
                        // near a token's length, for # and ##
                        for (0..1014 + pick(r, 14)) |_| try out.append(gpa, 'q');
                    } else try out.appendSlice(gpa, oneOf(r, &.{ "1", "x", "(y,z)", "\"s\"", "", "((", "))", "a b" }));
                }
                if (!chance(r, 8)) try out.append(gpa, ')');
            },
            19 => {
                try out.appendSlice(gpa, oneOf(r, &.{ "$evalint(", "$evalfloat(", "$evalint", "$bogus(", "$ evalint(" }));
                try genExpr(r, out);
                if (!chance(r, 6)) try out.append(gpa, ')');
            },
            20 => if (chance(r, 20)) try out.append(gpa, 0),
            else => try out.appendSlice(gpa, oneOf(r, &.{ "{", "}", "itemDef {", "name \"x\"", "rect 0 0 640 480", "-1", "- 2.5", "1 2 3", "\"a\" \"b\"", "\"a\" FOO \"b\"" })),
        }
    }
}

const Program = struct {
    files: [][]u8,
    file_names: []const []const u8,
    globals: [][]u8,
    seed: u64,

    fn deinit(p: *Program) void {
        for (p.files) |f| gpa.free(f);
        for (p.globals) |g| gpa.free(g);
        gpa.free(p.files);
        gpa.free(p.globals);
    }
};

const file_names = [_][]const u8{ "main.menu", "a.h", "b.h", "inc/c.h", "Main.menu" };

fn genProgram(r: std.Random) !Program {
    const nf = 1 + pick(r, 4);
    const files = try gpa.alloc([]u8, nf);
    for (files) |*f| {
        var out: std.ArrayList(u8) = .empty;
        try genText(r, &out, file_names[0..nf]);
        f.* = try out.toOwnedSlice(gpa);
    }
    const ng = pick(r, 3);
    const globals = try gpa.alloc([]u8, ng);
    for (globals) |*g| {
        var out: std.ArrayList(u8) = .empty;
        try genName(r, &out);
        if (chance(r, 2)) try out.appendSlice(gpa, oneOf(r, &.{ " 1", "(a) a+1", " \"s\"", "", " defined", "(a,a) a", " ##" }));
        g.* = try out.toOwnedSlice(gpa);
    }
    return .{ .files = files, .file_names = file_names[0..nf], .globals = globals, .seed = r.int(u64) };
}

// ---- running one on a side --------------------------------------------------

const strings_to_expect = [_][:0]const u8{ "{", "}", "(", ")", "A", "1", "\"s\"", "menuDef", "", "#" };
const folders = [_][:0]const u8{ "", "inc", "a%sb", "botfiles" };

fn expectArg(r: std.Random) [*c]u8 {
    return @constCast(strings_to_expect[pick(r, strings_to_expect.len)].ptr);
}

fn cstr(r: std.Random, list: []const [:0]const u8) [*c]u8 {
    return @constCast(list[pick(r, list.len)].ptr);
}

fn typeArg(r: std.Random) [2]c_int {
    const t: c_int = @intCast(pick(r, 7));
    const subs = [_]c_int{ 0, c.TT_DECIMAL, c.TT_HEX, c.TT_INTEGER, c.TT_FLOAT, c.TT_LONG | c.TT_UNSIGNED, c.TT_OCTAL | c.TT_BINARY, c.P_PARENTHESESOPEN, c.P_BRACEOPEN, -1, 60 };
    return .{ t, subs[pick(r, subs.len)] };
}

/// A small punctuation table of each side's own (the parser links them)
fn smallTable() [6]c.punctuation_t {
    return .{
        .{ .p = @constCast("::"), .n = c.P_CPP1, .next = null },
        .{ .p = @constCast("("), .n = c.P_PARENTHESESOPEN, .next = null },
        .{ .p = @constCast(")"), .n = c.P_PARENTHESESCLOSE, .next = null },
        .{ .p = @constCast(":"), .n = c.P_COLON, .next = null },
        .{ .p = @constCast("#"), .n = c.P_PRECOMP, .next = null },
        .{ .p = null, .n = 0, .next = null },
    };
}

fn run(comptime S: type, p: *const Program) void {
    var prng = std.Random.DefaultPrng.init(p.seed);
    const r = prng.random();
    const blocks = u_blocks();
    for (p.globals) |g| {
        var z: [2048]u8 = undefined;
        const s = std.fmt.bufPrintSentinel(&z, "{s}", .{g}, 0) catch continue;
        log("global {d}", .{S.pcAddGlobal(s.ptr)});
    }
    if (p.globals.len != 0 and chance(r, 4)) log("remove global {d}", .{S.pcRemoveGlobal(cstr(r, &.{ "A", "FOO", "x" }))});
    switch (pick(r, 3)) {
        0 => runHandles(S, p, r),
        1 => runSource(S, p, r),
        else => runScript(S, p, r),
    }
    S.pcRemoveAllGlobal();
    log("blocks {d}", .{u_blocks() - blocks});
    if (u_blocks() != blocks) {
        // (both leaked alike would compare the same)
        std.debug.print("seed {x}: {d} blocks left\n", .{ p.seed, u_blocks() - blocks });
        leaked = true;
    }
}

fn runHandles(comptime S: type, p: *const Program, r: std.Random) void {
    var handles: [4]c_int = @splat(0);
    var n: usize = 0;
    var steps: usize = 0;
    while (steps < 3000) : (steps += 1) {
        if (n < handles.len and (n == 0 or chance(r, 200))) {
            var z: [64]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&z, "{s}", .{p.file_names[pick(r, p.file_names.len)]}, 0) catch unreachable;
            handles[n] = S.loadHandle(name.ptr);
            log("load {s} {d}", .{ name, handles[n] });
            if (handles[n] == 0) break;
            n += 1;
        }
        const h = handles[pick(r, n)];
        var t: c.pc_token_t = undefined;
        @memset(std.mem.asBytes(&t), 0x33);
        const got = S.readHandle(h, &t);
        log("read {d} {d}: '{f}' {d} {x} {d} {x}", .{ h, got, shown(&t.string), t.type, t.subtype, t.intvalue, @as(u32, @bitCast(t.floatvalue)) });
        var name: [1100]u8 = undefined;
        var line: c_int = -7;
        log("at {d} '{f}' {d}", .{ S.fileAndLine(h, &name, &line), shown(&name), line });
        if (got == 0) {
            _ = S.freeHandle(h);
            for (handles[0..n], 0..) |x, i| {
                if (x == h) {
                    handles[i] = handles[n - 1];
                    n -= 1;
                    break;
                }
            }
            if (n == 0) break;
        }
    }
    S.checkOpen();
    for (handles[0..n]) |h| log("free {d}", .{S.freeHandle(h)});
    log("free bad {d} {d}", .{ S.freeHandle(0), S.freeHandle(64) });
}

fn runSource(comptime S: type, p: *const Program, r: std.Random) void {
    S.pcSetBaseFolder(cstr(r, &folders));
    const src = if (chance(r, 2)) S.loadSourceMemory(p.files[0].ptr, @intCast(p.files[0].len), @constCast("mem.menu")) else S.loadSourceFile("main.menu");
    log("source {d}", .{@intFromBool(src != null)});
    if (src == null) return;
    var last: Token = std.mem.zeroes(Token);
    var steps: usize = 0;
    while (steps < 1500) : (steps += 1) {
        var t: Token = undefined;
        @memset(std.mem.asBytes(&t), 0x44);
        const op = pick(r, 40);
        var token = true;
        const got: c_int = switch (op) {
            0 => S.pcExpectString(src, expectArg(r)),
            1 => blk: {
                const a = typeArg(r);
                break :blk S.pcExpectType(src, a[0], a[1], &t);
            },
            2 => S.pcExpectAny(src, &t),
            3 => S.pcCheckString(src, expectArg(r)),
            4 => blk: {
                const a = typeArg(r);
                break :blk S.pcCheckType(src, a[0], a[1], &t);
            },
            5 => S.pcSkipUntil(src, expectArg(r)),
            6 => blk: {
                token = false;
                S.pcUnreadLast(src);
                break :blk -1;
            },
            7 => blk: {
                token = false;
                S.pcUnread(src, &last);
                break :blk -1;
            },
            8 => S.pcReadLine(src, &t),
            9 => blk: {
                token = false;
                break :blk S.pcAddDefine(src, cstr(r, &.{ "A 1", "F(a) a a", "B", "G(a,b) a ## b", "", "1", "C \"x\"", "__LINE__ 2" }));
            },
            10 => blk: {
                token = false;
                if (chance(r, 8)) S.pcAddBuiltins(src);
                break :blk -1;
            },
            11 => blk: {
                token = false;
                S.pcSetIncludePath(src, cstr(r, &.{ "", "inc", "inc/", "a\\", "long/path/that/is/longer/than/sixty/four/characters/for/the/test/x" }));
                break :blk -1;
            },
            12 => blk: {
                token = false;
                S.pcSetBaseFolder(cstr(r, &folders));
                break :blk -1;
            },
            else => S.pcRead(src, &t),
        };
        if (token) {
            logToken("pc", got, &t);
            log("white {d}", .{S.pcWhiteBefore(&t)});
            if (got != 0 and (op == 1 or op == 2 or op == 4 or op == 8 or 13 <= op)) last = t;
        } else log("op {d} {d}", .{ op, got });
        if (got == 0 and chance(r, 3)) break;
    }
    S.freeSource(src);
}

fn runScript(comptime S: type, p: *const Program, r: std.Random) void {
    S.setBaseFolder(cstr(r, &folders));
    const s = if (chance(r, 2)) S.loadScriptMemory(p.files[0].ptr, @intCast(p.files[0].len), @constCast("mem.txt")) else S.loadScriptFile(cstr(r, &.{ "main.menu", "a.h", "b.h" }));
    log("script {d}", .{@intFromBool(s != null)});
    if (s == null) return;
    var table = smallTable();
    if (chance(r, 4)) S.setFlags(s, @intCast(pick(r, 128)));
    var last: Token = std.mem.zeroes(Token);
    var steps: usize = 0;
    while (steps < 1500) : (steps += 1) {
        var t: Token = undefined;
        @memset(std.mem.asBytes(&t), 0x55);
        switch (pick(r, 40)) {
            0 => log("expect {d}", .{S.expectString(s, expectArg(r))}),
            1 => {
                const a = typeArg(r);
                logToken("type", S.expectType(s, a[0], a[1], &t), &t);
            },
            2 => logToken("any", S.expectAny(s, &t), &t),
            3 => log("check {d}", .{S.checkString(s, expectArg(r))}),
            4 => {
                const a = typeArg(r);
                logToken("checktype", S.checkType(s, a[0], a[1], &t), &t);
            },
            5 => log("skip {d}", .{S.skipUntil(s, expectArg(r))}),
            6 => S.unreadLast(s),
            7 => S.unread(s, &last),
            8 => log("white {d}", .{S.nextWhite(s)}),
            9 => log("int {d}", .{S.signedInt(s)}),
            10 => log("float {x}", .{@as(u64, @bitCast(S.signedFloat(s)))}),
            11 => if (chance(r, 3)) S.setPunctuations(s, if (chance(r, 2)) &table else null),
            12 => S.setFlags(s, @intCast(pick(r, 128))),
            13 => log("flags {d}", .{S.getFlags(s)}),
            14 => if (chance(r, 10)) S.reset(s),
            15 => log("punct '{f}'", .{shown(S.punctuationFromNum(s, @intCast(pick(r, 60))))}),
            16 => {
                var copy = last.string;
                if (chance(r, 2)) S.stripDouble(&copy) else S.stripSingle(&copy);
                log("strip '{f}'", .{shown(&copy)});
            },
            else => {
                const got = S.readToken(s, &t);
                logToken("read", got, &t);
                if (got != 0) last = t;
            },
        }
        log("end {d}", .{S.endOf(s)});
        logScript(s);
        if (S.endOf(s) != 0 and chance(r, 20)) break;
    }
    S.freeScript(s);
}

var leaked = false;

fn both(p: *const Program) !void {
    u_files_clear();
    for (p.files, p.file_names) |f, n| {
        var z: [64]u8 = undefined;
        const name = try std.fmt.bufPrintSentinel(&z, "{s}", .{n}, 0);
        u_file_add(name.ptr, f.ptr, @intCast(f.len));
    }
    u_log_clear();
    u_side(0);
    run(C, p);
    var len: usize = undefined;
    const ref = try gpa.dupe(u8, u_log_text(&len)[0..len]);
    defer gpa.free(ref);
    u_log_clear();
    u_side(1);
    run(Z, p);
    const zig = u_log_text(&len)[0..len];
    if (leaked) return error.Leak;
    if (!std.mem.eql(u8, ref, zig)) {
        if (std.c.getenv("BOT_PARSE_DUMP")) |dir| {
            // both logs in full, as dir/c.log and dir/zig.log
            for ([_][]const u8{ ref, zig }, [_][]const u8{ "c", "zig" }) |l, side| {
                var path: [1024]u8 = undefined;
                const fp = std.c.fopen(try std.fmt.bufPrintSentinel(&path, "{s}/{s}.log", .{ dir, side }, 0), "wb") orelse continue;
                _ = std.c.fwrite(l.ptr, 1, l.len, fp);
                _ = std.c.fclose(fp);
            }
        }
        const at = std.mem.indexOfDiff(u8, ref, zig).?;
        const from = if (at < 600) 0 else std.mem.findScalarLast(u8, ref[0 .. at - 400], '\n') orelse 0;
        std.debug.print("\n---- differs at {d} (seed {x})\nC:   {s}\nZig: {s}\n", .{ at, p.seed, ref[from..@min(ref.len, at + 300)], zig[from..@min(zig.len, at + 300)] });
        for (p.files, p.file_names) |f, n| std.debug.print("== {s}:\n{f}\n", .{ n, Shown(4000){ .bytes = f } });
        for (p.globals) |g| std.debug.print("global: {s}\n", .{g});
        return error.Differ;
    }
}

test "random programs" {
    u_start();
    const n: usize = if (std.c.getenv("BOT_PARSE_FUZZ")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 3000;
    var prng = std.Random.DefaultPrng.init(0x5c41_9b07);
    const r = prng.random();
    const trace = std.c.getenv("BOT_PARSE_TRACE") != null;
    for (0..n) |i| {
        var p = try genProgram(r);
        defer p.deinit();
        if (trace) std.debug.print("program {d} seed {x}\n", .{ i, p.seed });
        if (std.c.getenv("BOT_PARSE_ONE")) |one| {
            // that program alone, on the side BOT_PARSE_SIDE (c or zig)
            if (i != try std.fmt.parseInt(usize, std.mem.span(one), 10)) {
                // BOT_PARSE_UPTO: the ones before it too, on both sides
                if (std.c.getenv("BOT_PARSE_UPTO") != null) try both(&p);
                continue;
            }
            u_log_clear();
            for (p.files, p.file_names) |f, fname| std.debug.print("== {s}:\n{f}\n", .{ fname, Shown(4000){ .bytes = f } });
            for (p.globals) |g| std.debug.print("global: {s}\n", .{g});
            u_files_clear();
            for (p.files, p.file_names) |f, fname| {
                var z: [64]u8 = undefined;
                u_file_add((try std.fmt.bufPrintSentinel(&z, "{s}", .{fname}, 0)).ptr, f.ptr, @intCast(f.len));
            }
            const side = std.c.getenv("BOT_PARSE_SIDE") orelse "c";
            if (side[0] == 'z') run(Z, &p) else run(C, &p);
            return;
        }
        try both(&p);
    }
}

fn readRaw(comptime S: type, data: []u8) void {
    const blocks = u_blocks();
    const src = S.loadSourceMemory(data.ptr, @intCast(data.len), @constCast("raw.menu"));
    if (src == null) return;
    var t: Token = undefined;
    while (true) {
        @memset(std.mem.asBytes(&t), 0x66);
        const got = S.pcRead(src, &t);
        logToken("raw", got, &t);
        if (got == 0) break;
    }
    S.freeSource(src);
    log("blocks {d}", .{u_blocks() - blocks});
}

test "lengths near a token's" {
    // # and ## and strings joined, at each length around MAX_TOKEN
    u_start();
    var n: usize = 1000;
    while (n < 1030) : (n += 1) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.appendSlice(gpa, "#define S(a) #a\n#define M(a,b) a ## b\n#define Q(a) \"x\" #a\n");
        const only = if (std.c.getenv("BOT_PARSE_CALL")) |v| v[0] - '0' else 9;
        for ([_][]const u8{ "S(", "Q(", "M(", "M(a" }, 0..) |call, ci| {
            if (only != 9 and ci != only) continue;
            try out.appendSlice(gpa, call);
            try out.appendNTimes(gpa, 'q', n - call.len);
            if (call[0] == 'M') try out.appendSlice(gpa, ", q12");
            try out.appendSlice(gpa, ")\n");
        }
        try out.append(gpa, '"');
        try out.appendNTimes(gpa, 's', n / 2);
        try out.appendSlice(gpa, "\" \"");
        try out.appendNTimes(gpa, 't', n - n / 2);
        try out.appendSlice(gpa, "\"\n");
        // read through the handles, as the menus are, and as raw tokens
        u_files_clear();
        u_file_add("main.menu", out.items.ptr, @intCast(out.items.len));
        u_log_clear();
        u_side(0);
        _ = readAll(C, "main.menu");
        readRaw(C, out.items);
        var len: usize = undefined;
        const ref = try gpa.dupe(u8, u_log_text(&len)[0..len]);
        defer gpa.free(ref);
        u_log_clear();
        u_side(1);
        _ = readAll(Z, "main.menu");
        readRaw(Z, out.items);
        const zig = u_log_text(&len)[0..len];
        if (!std.mem.eql(u8, ref, zig)) {
            const at = std.mem.indexOfDiff(u8, ref, zig).?;
            std.debug.print("\nlength {d} differs at {d}:\nC:   {s}\nZig: {s}\n", .{ n, at, ref[at -| 100..@min(ref.len, at + 200)], zig[at -| 100..@min(zig.len, at + 200)] });
            return error.Differ;
        }
    }
}

// ---- the corpus -------------------------------------------------------------

fn corpusFiles() !?[][:0]u8 {
    const list = std.c.getenv("BOT_CORPUS_LIST") orelse return null;
    const fp = std.c.fopen(list, "rb") orelse return error.NoList;
    defer _ = std.c.fclose(fp);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var buf: [65536]u8 = undefined;
    while (true) {
        const got = std.c.fread(&buf, 1, buf.len, fp);
        if (got == 0) break;
        try text.appendSlice(gpa, buf[0..got]);
    }
    var out: std.ArrayList([:0]u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text.items, '\n');
    while (it.next()) |l| try out.append(gpa, try gpa.dupeSentinel(u8, l, 0));
    return try out.toOwnedSlice(gpa);
}

fn readAll(comptime S: type, path: [*:0]const u8) usize {
    const blocks = u_blocks();
    // the bot files as the bot library reads them, from its base folder
    // (where their #includes are)
    // (LoadSourceFile, as the handles clear the base folder)
    const bot = "botfiles/";
    if (std.mem.startsWith(u8, std.mem.span(path), bot)) {
        S.pcSetBaseFolder(@constCast("botfiles"));
        defer S.pcSetBaseFolder(@constCast(""));
        const src = S.loadSourceFile(path + bot.len);
        if (src == null) return 0;
        var n: usize = 0;
        var t: Token = undefined;
        while (true) : (n += 1) {
            @memset(std.mem.asBytes(&t), 0x77);
            const got = S.pcRead(src, &t);
            logToken("bot", got, &t);
            if (got == 0) break;
        }
        S.freeSource(src);
        log("blocks {d}", .{u_blocks() - blocks});
        return n;
    }
    const h = S.loadHandle(path);
    if (h == 0) return 0;
    var n: usize = 0;
    var t: c.pc_token_t = undefined;
    while (S.readHandle(h, &t) != 0) : (n += 1) {
        log("{d} '{f}' {d} {x} {d} {x}", .{ n, shown(&t.string), t.type, t.subtype, t.intvalue, @as(u32, @bitCast(t.floatvalue)) });
    }
    _ = S.freeHandle(h);
    log("blocks {d}", .{u_blocks() - blocks});
    if (u_blocks() != blocks) {
        std.debug.print("{s} {s}: {d} blocks left\n", .{ path, if (S == C) "C" else "Zig", u_blocks() - blocks });
        leaked = true;
    }
    return n;
}

test "corpus (BOT_CORPUS=dir, BOT_CORPUS_LIST=file)" {
    const dir = std.c.getenv("BOT_CORPUS") orelse return error.SkipZigTest;
    const files = try corpusFiles() orelse return error.SkipZigTest;
    defer {
        for (files) |f| gpa.free(f);
        gpa.free(files);
    }
    u_start();
    u_files_clear();
    u_folder(dir);
    var tokens: usize = 0;
    for (files) |f| {
        u_log_clear();
        u_side(0);
        _ = readAll(C, f.ptr);
        var len: usize = undefined;
        const ref = try gpa.dupe(u8, u_log_text(&len)[0..len]);
        defer gpa.free(ref);
        u_log_clear();
        u_side(1);
        const got = readAll(Z, f.ptr);
        tokens += got;
        if (std.c.getenv("BOT_PARSE_COUNTS") != null) std.debug.print("{d} {s}\n", .{ got, f });
        const zig = u_log_text(&len)[0..len];
        if (!std.mem.eql(u8, ref, zig)) {
            const at = std.mem.indexOfDiff(u8, ref, zig).?;
            std.debug.print("\n{s} differs at {d}:\nC:   {s}\nZig: {s}\n", .{ f, at, ref[at -| 200..@min(ref.len, at + 200)], zig[at -| 200..@min(zig.len, at + 200)] });
            return error.Differ;
        }
    }
    try testing.expect(!leaked);
    std.debug.print("\ncorpus: {d} files, {d} tokens the same\n", .{ files.len, tokens });
    if (std.c.getenv("BOT_PARSE_BENCH") == null) return;
    u_log_quiet(1);
    defer u_log_quiet(0);
    var times: [2]u64 = undefined;
    inline for (.{ C, Z }, 0..) |S, i| {
        var best: u64 = std.math.maxInt(u64);
        for (0..5) |_| {
            const t0 = now();
            for (0..4) |_| for (files) |f| {
                _ = readAll(S, f.ptr);
            };
            best = @min(best, now() - t0);
        }
        times[i] = best;
    }
    std.debug.print("bench: C {d} us, Zig {d} us, Zig/C {d:.2}\n", .{ times[0] / 1000, times[1] / 1000, @as(f64, @floatFromInt(times[1])) / @as(f64, @floatFromInt(times[0])) });
}

fn now() u64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return @as(u64, @intCast(t.sec)) * 1_000_000_000 + @as(u64, @intCast(t.nsec));
}
