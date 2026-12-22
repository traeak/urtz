//! The bots' chat (be_ai_chat.c): the console messages a bot has seen,
//! matching them with templates (match.c), synonyms (syn.c), random strings
//! (rnd.c), a bot's own chat lines (its _t.c) and replies (rchat.c), and
//! putting a message together from them.
//!
//! In a message ESC starts a variable, ESC v number ESC, or a random string,
//! ESC r name ESC.
//!
//! Faults of the C, fixed here and in the C (tested in chat_test.zig;
//! docs/engine-notes.md has how each was shown):
//!  - outside memory: max_messages below 1; a word looked for after a
//!    separator at the string's end, or after a synonym not replaced there;
//!    long numbers and names in a chat line; many bot names in a reply's key;
//!    a variable numbered 8, or below 0 by a player's text; a variable
//!    starting past character 127, which was also lost; a variable with the
//!    length of an earlier match; a message that filled its buffer; a
//!    negative length or no size asked for by the game;
//!  - used after it was freed: chat lines kept for other bots, when a bot
//!    loaded others; the source of synonyms lacking a }; the messages after a
//!    shutdown;
//!  - the chat lines asked for with no chat file loaded read address 0;
//!  - a chat type's name of 32 characters or more, and a message that failed
//!    half-way, had no end;
//!  - left: the last chat state at a shutdown, chat lines when
//!    bot_reloadcharacters was put off, the source of a reply ending at a (;
//!  - random() of 1 chose the one past the last: no message;
//!  - a reply used lately was chosen when there were others;
//!  - the second of two tildes stayed, and white space after a longer one.
//! Kept as the C does them: a word after two separators isn't found; an
//! unmatched key leaves its variables to the others; priorities are compared
//! as whole numbers; files are read twice, and trusted not to change
//! between; a variable starting at character 255 is empty.
//!
//! Not ported, as nothing calls them: the dumps, BotPrintReplyChatKeys and
//! BotResetChatAI.

const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
const toInt = @import("weap.zig").toInt;
const random = @import("weight.zig").random;

const ESC = 0x01;
const MAX_MESSAGE = c.MAX_MESSAGE_SIZE;
/// seconds a chat line isn't used again
const RECENTTIME = 20;
/// a match variable's offset, a char, when it has none
const NOMATCH = 255;

const Str = [*:0]u8;
const Token = c.token_t;
const Source = *c.source_t;
const Match = c.bot_match_t;
const ConsoleMessage = c.bot_consolemessage_t;

// ---- the data ----

const ChatMessage = extern struct {
    text: Str,
    /// when it may be used again
    time: f32,
    next: ?*ChatMessage,
};
const ChatType = extern struct {
    name: [c.MAX_CHATTYPE_NAME]u8,
    numchatmessages: c_int,
    first: ?*ChatMessage,
    next: ?*ChatType,
};
const Chat = extern struct { types: ?*ChatType };

const RandomString = extern struct { string: Str, next: ?*RandomString };
const RandomList = extern struct {
    string: Str,
    numstrings: c_int,
    first: ?*RandomString,
    next: ?*RandomList,
};

const Synonym = extern struct { string: Str, weight: f32, next: ?*Synonym };
const SynonymList = extern struct {
    context: c_ulong,
    totalweight: f32,
    /// the others are replaced with it
    first: ?*Synonym,
    next: ?*SynonymList,
};

const MatchString = extern struct { string: Str, next: ?*MatchString };
const MT_VARIABLE = 1;
const MT_STRING = 2;
const MatchPiece = extern struct {
    type: c_int,
    /// any of them
    first: ?*MatchString,
    variable: c_int,
    next: ?*MatchPiece,
};
const MatchTemplate = extern struct {
    context: c_ulong,
    type: c_int,
    subtype: c_int,
    first: ?*MatchPiece,
    next: ?*MatchTemplate,
};

const KEY_AND = 1; // must be there
const KEY_NOT = 2; // may not be there
const KEY_NAME = 4; // the bot's name
const KEY_STRING = 8;
const KEY_VARIABLES = 16; // a match template
const KEY_BOTNAMES = 32; // one of these bots
const KEY_FEMALE = 64;
const KEY_MALE = 128;
const KEY_GENDERLESS = 256;
const ReplyKey = extern struct {
    flags: c_int,
    string: ?Str,
    match: ?*MatchPiece,
    next: ?*ReplyKey,
};
const ReplyChat = extern struct {
    keys: ?*ReplyKey,
    priority: f32,
    numchatmessages: c_int,
    first: ?*ChatMessage,
    next: ?*ReplyChat,
};

const ChatState = extern struct {
    gender: c_int,
    client: c_int,
    name: [32]u8,
    message: [MAX_MESSAGE]u8,
    /// of the last console message
    handle: c_int,
    first: ?*ConsoleMessage,
    last: ?*ConsoleMessage,
    numconsolemessages: c_int,
    chat: ?*Chat,
};
/// chat lines kept for other bots
const Kept = extern struct {
    chat: ?*Chat,
    filename: [c.MAX_QPATH]u8,
    chatname: [c.MAX_QPATH]u8,
};

var kept: [c.MAX_CLIENTS]?*Kept = @splat(null);
var botchatstates: [c.MAX_CLIENTS + 1]?*ChatState = @splat(null);
var consolemessageheap: ?[*]ConsoleMessage = null;
var freeconsolemessages: ?*ConsoleMessage = null;
var matchtemplates: ?*MatchTemplate = null;
var synonyms: ?*SynonymList = null;
var randomstrings: ?*RandomList = null;
var replychats: ?*ReplyChat = null;

// ---- helpers ----

fn str(comptime s: []const u8) [*c]u8 {
    return @constCast(s.ptr);
}
fn span(s: [*c]const u8) [:0]const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(s)));
}
fn eql(token: *const Token, s: []const u8) bool {
    return std.mem.eql(u8, span(&token.string), s);
}
fn libVar(comptime name: []const u8) bool {
    return c.LibVarGetValue(str(name)) != 0;
}
/// one of n, by random() (which can be 1); -1 of none
fn oneOf(n: c_int) c_int {
    return @min(toInt(random() * cast(f32, n)), n - 1);
}

fn hunk(T: type, extra: usize) *T {
    return @ptrCast(@alignCast(c.GetClearedHunkMemory(cast(c_ulong, @sizeOf(T) + extra)).?));
}
/// a T with a string after it
fn hunkWithString(T: type, comptime field: []const u8, s: []const u8) *T {
    const t = hunk(T, s.len + 1);
    const p = @as([*]u8, @ptrCast(t)) + @sizeOf(T);
    @memcpy(p[0..s.len], s);
    @field(t, field) = @ptrCast(p);
    return t;
}

/// The files read twice: first the size is reckoned (no block), then the same
/// things are put one after the other in a block of that size.
const Block = struct {
    base: ?[*]u8 = null,
    size: usize = 0,

    fn item(b: *Block, T: type) ?*T {
        const at = b.size;
        b.size += @sizeOf(T);
        return @ptrCast(@alignCast((b.base orelse return null) + at));
    }
    fn string(b: *Block, s: []const u8) ?Str {
        const at = b.size;
        b.size += std.mem.alignForward(usize, s.len + 1, @sizeOf(*u8));
        const p = (b.base orelse return null) + at;
        @memcpy(p[0..s.len], s);
        p[s.len] = 0;
        return @ptrCast(p);
    }
};

/// a file is wrong; the parser has told
const Bad = error{Bad};

fn load(file: [*c]u8) ?Source {
    c.PC_SetBaseFolder(str(c.BOTFILESBASEFOLDER));
    const source: ?Source = c.LoadSourceFile(file);
    if (source == null) c.botimport.Print.?(c.PRT_ERROR, str("counldn't load %s\n"), file);
    return source;
}
fn expect(source: Source, comptime s: []const u8) Bad!void {
    if (c.PC_ExpectTokenString(source, str(s)) == 0) return error.Bad;
}
fn expectType(source: Source, kind: c_int, subtype: c_int, token: *Token) Bad!void {
    if (c.PC_ExpectTokenType(source, kind, subtype, token) == 0) return error.Bad;
}
/// a string, without its quotes
fn expectString(source: Source, token: *Token) Bad![:0]const u8 {
    try expectType(source, c.TT_STRING, 0, token);
    return unquoted(token);
}
fn unquoted(token: *Token) [:0]const u8 {
    c.StripDoubleQuotes(&token.string);
    return span(&token.string);
}
fn expectAny(source: Source, token: *Token) Bad!void {
    if (c.PC_ExpectAnyToken(source, token) == 0) return error.Bad;
}
fn check(source: Source, comptime s: []const u8) bool {
    return c.PC_CheckTokenString(source, str(s)) != 0;
}
fn isInteger(token: *const Token) bool {
    return token.type == c.TT_NUMBER and token.subtype & c.TT_INTEGER != 0;
}
fn intOf(token: *const Token) c_int {
    return @bitCast(@as(c_uint, @truncate(token.intvalue)));
}

fn fromHandle(handle: c_int) ?*ChatState {
    if (handle <= 0 or c.MAX_CLIENTS < handle) {
        c.botimport.Print.?(c.PRT_FATAL, str("chat state handle %d out of range\n"), handle);
        return null;
    }
    return botchatstates[cast(usize, handle)] orelse {
        c.botimport.Print.?(c.PRT_FATAL, str("invalid chat state %d\n"), handle);
        return null;
    };
}

// ---- the console messages ----

fn initConsoleMessageHeap() void {
    if (consolemessageheap) |heap| c.FreeMemory(heap);
    consolemessageheap = null;
    freeconsolemessages = null;
    const max = toInt(c.LibVarValue(str("max_messages"), str("1024")));
    if (max < 1 or std.math.maxInt(c_int) / @sizeOf(ConsoleMessage) <= max) return;
    const n = cast(usize, max);
    const block = c.GetClearedHunkMemory(cast(c_ulong, n * @sizeOf(ConsoleMessage))) orelse return;
    const heap: [*]ConsoleMessage = @ptrCast(@alignCast(block));
    for (0..n) |i| {
        heap[i].prev = if (i == 0) null else &heap[i - 1];
        heap[i].next = if (i + 1 < n) &heap[i + 1] else null;
    }
    consolemessageheap = heap;
    freeconsolemessages = &heap[0];
}

fn allocConsoleMessage() ?*ConsoleMessage {
    const m = freeconsolemessages orelse return null;
    freeconsolemessages = m.next;
    if (freeconsolemessages) |f| f.prev = null;
    return m;
}

fn freeConsoleMessage(m: *ConsoleMessage) void {
    if (freeconsolemessages) |f| f.prev = m;
    m.prev = null;
    m.next = freeconsolemessages;
    freeconsolemessages = m;
}

export fn BotRemoveConsoleMessage(chatstate: c_int, handle: c_int) void {
    const cs = fromHandle(chatstate) orelse return;
    var at = cs.first;
    while (at) |m| : (at = m.next) {
        if (m.handle != handle) continue;
        if (m.next != null) m.next.*.prev = m.prev else cs.last = m.prev;
        if (m.prev != null) m.prev.*.next = m.next else cs.first = m.next;
        freeConsoleMessage(m);
        cs.numconsolemessages -= 1;
        return;
    }
}

export fn BotQueueConsoleMessage(chatstate: c_int, kind: c_int, message: [*c]u8) void {
    const cs = fromHandle(chatstate) orelse return;
    const m = allocConsoleMessage() orelse {
        c.botimport.Print.?(c.PRT_ERROR, str("empty console message heap\n"));
        return;
    };
    cs.handle += 1;
    if (cs.handle <= 0 or 8192 < cs.handle) cs.handle = 1;
    m.handle = cs.handle;
    m.time = c.AAS_Time();
    m.type = kind;
    c.Q_strncpyz(&m.message, message, MAX_MESSAGE);
    m.next = null;
    m.prev = cs.last;
    if (cs.last) |last| last.next = m else cs.first = m;
    cs.last = m;
    cs.numconsolemessages += 1;
}

export fn BotNextConsoleMessage(chatstate: c_int, cm: [*c]ConsoleMessage) c_int {
    const cs = fromHandle(chatstate) orelse return 0;
    const m = cs.first orelse return 0;
    // (not the pointers: the game's are of another size, and there may be no
    // room for them)
    cm.*.handle = m.handle;
    cm.*.time = m.time;
    cm.*.type = m.type;
    c.Q_strncpyz(&cm.*.message, &m.message, MAX_MESSAGE);
    return m.handle;
}

export fn BotNumConsoleMessages(chatstate: c_int) c_int {
    const cs = fromHandle(chatstate) orelse return 0;
    return cs.numconsolemessages;
}

// ---- strings ----

fn isWhiteSpace(ch: u8) bool {
    return switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '(', ')', '?', ':', '\'', '/', ',', '.', '[', ']', '-', '_', '+', '=' => false,
        else => true,
    };
}

fn removeTildes(message: Str) void {
    var n: usize = 0;
    for (span(message)) |ch| {
        if (ch == '~') continue;
        message[n] = ch;
        n += 1;
    }
    message[n] = 0;
}

/// one space for any white space, and none at the start and end
export fn UnifyWhiteSpaces(string: [*c]u8) void {
    var n: usize = 0;
    var gap = false;
    for (span(string)) |ch| {
        if (isWhiteSpace(ch)) {
            gap = true;
            continue;
        }
        if (gap and n != 0) {
            string[n] = ' ';
            n += 1;
        }
        gap = false;
        string[n] = ch;
        n += 1;
    }
    string[n] = 0;
}

fn startsWith(text: []const u8, s: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(text, s);
}

/// where one string is in the other, -1 for nowhere
export fn StringContains(str1: [*c]u8, str2: [*c]u8, casesensitive: c_int) c_int {
    if (str1 == null or str2 == null) return -1;
    const at = if (casesensitive != 0) std.mem.find(u8, span(str1), span(str2)) else find(span(str1), span(str2));
    return if (at) |i| cast(c_int, i) else -1;
}
fn find(text: []const u8, s: []const u8) ?usize {
    if (text.len < s.len) return null;
    for (0..text.len - s.len + 1) |i| {
        if (startsWith(text[i..], s)) return i;
    }
    return null;
}

fn isWordEnd(ch: u8) bool {
    return ch == ' ' or ch == '.' or ch == ',' or ch == '!';
}
/// where a word is in a text (or at its start, whatever is before it); one
/// after two separators isn't found
fn findWord(text: []const u8, word: []const u8) ?usize {
    if (text.len < word.len) return null;
    var at: usize = 0;
    for (0..text.len - word.len + 1) |i| {
        if (i != 0) {
            while (at < text.len and !isWordEnd(text[at])) at += 1;
            if (at == text.len) return null;
            at += 1;
        }
        const rest = text[at..];
        if (startsWith(rest, word) and (rest.len == word.len or isWordEnd(rest[word.len]))) return at;
        if (rest.len == 0) return null;
        at += 1;
    }
    return null;
}

// ---- synonyms ----

/// Puts a string in the place of len characters, when there is room.
fn replaceAt(string: Str, size: usize, at: usize, len: usize, new: []const u8) bool {
    const text = span(string);
    if (size <= text.len - len + new.len) return false;
    const rest = text.len + 1 - (at + len);
    @memmove(string[at + new.len ..][0..rest], string[at + len ..][0..rest]);
    @memcpy(string[at..][0..new.len], new);
    return true;
}

fn replaceWords(string: Str, size: usize, synonym: []const u8, replacement: []const u8) void {
    var found = findWord(span(string), synonym);
    while (found) |at| {
        const text = span(string);
        // not when it is part of the replacement already there
        var from: usize = 0;
        const inside = while (findWord(text[from..], replacement)) |r| {
            const w = from + r;
            if (w <= at and at < w + replacement.len) break true;
            from = w + 1;
        } else false;
        if (!inside) _ = replaceAt(string, size, at, synonym.len, replacement);
        const next = @min(at + replacement.len, span(string).len);
        found = if (findWord(span(string)[next..], synonym)) |r| next + r else null;
    }
}

fn loadSynonyms(filename: [*c]u8) ?*SynonymList {
    var list: ?*SynonymList = null;
    var block: Block = .{};
    for (0..2) |pass| {
        if (pass != 0) block = .{ .base = if (block.size == 0) null else @ptrCast(c.GetClearedHunkMemory(cast(c_ulong, block.size))) };
        const source = load(filename) orelse return null;
        defer c.FreeSource(source);
        list = parseSynonyms(source, &block) catch return null;
    }
    c.botimport.Print.?(c.PRT_MESSAGE, str("loaded %s\n"), filename);
    return list;
}

fn parseSynonyms(source: Source, block: *Block) Bad!?*SynonymList {
    var token: Token = undefined;
    var list: ?*SynonymList = null;
    var end = &list;
    var context: c_ulong = 0;
    var stack: [32]c_ulong = undefined;
    var level: usize = 0;
    while (c.PC_ReadToken(source, &token) != 0) {
        if (token.type == c.TT_NUMBER) {
            context |= token.intvalue;
            stack[level] = token.intvalue;
            level += 1;
            if (level == stack.len) {
                c.SourceError(source, str("more than 32 context levels"));
                return error.Bad;
            }
            try expect(source, "{");
        } else if (token.type == c.TT_PUNCTUATION) {
            if (eql(&token, "}")) {
                if (level == 0) {
                    c.SourceError(source, str("too many }"));
                    return error.Bad;
                }
                level -= 1;
                context &= ~stack[level];
            } else if (eql(&token, "[")) {
                const syn = block.item(SynonymList);
                if (syn) |s| {
                    s.* = .{ .context = context, .totalweight = 0, .first = null, .next = null };
                    end.* = s;
                    end = &s.next;
                }
                try parseSynonymList(source, block, syn);
            } else {
                c.SourceError(source, str("unexpected %s"), &token.string);
                return error.Bad;
            }
        }
    }
    if (level != 0) {
        c.SourceError(source, str("missing }"));
        return error.Bad;
    }
    return list;
}

fn parseSynonymList(source: Source, block: *Block, list: ?*SynonymList) Bad!void {
    var token: Token = undefined;
    var last: ?*Synonym = null;
    var n: usize = 0;
    while (true) {
        try expect(source, "(");
        const s = try expectString(source, &token);
        if (s.len == 0) {
            c.SourceError(source, str("empty string"), &token.string);
            return error.Bad;
        }
        const synonym = block.item(Synonym);
        const string = block.string(s);
        n += 1;
        try expect(source, ",");
        try expectType(source, c.TT_NUMBER, 0, &token);
        try expect(source, ")");
        if (synonym) |syn| {
            syn.* = .{ .string = string.?, .weight = cast(f32, token.floatvalue), .next = null };
            if (last) |l| l.next = syn else list.?.first = syn;
            last = syn;
            list.?.totalweight += syn.weight;
        }
        if (check(source, "]")) break;
        try expect(source, ",");
    }
    if (n < 2) {
        c.SourceError(source, str("synonym must have at least two entries\n"));
        return error.Bad;
    }
}

/// each synonym with the first of its list
export fn BotReplaceSynonyms(string: [*c]u8, size: c_int, context: c_ulong) void {
    if (size <= 0) return;
    var at = synonyms;
    while (at) |list| : (at = list.next) {
        if (list.context & context == 0) continue;
        const first = list.first.?;
        var other = first.next;
        while (other) |s| : (other = s.next) replaceWords(@ptrCast(string), cast(usize, size), span(s.string), span(first.string));
    }
}

/// all of a list with one of them, chosen by weight
fn replaceWeightedSynonyms(string: Str, size: usize, context: c_ulong) void {
    var at = synonyms;
    while (at) |list| : (at = list.next) {
        if (list.context & context == 0) continue;
        const weight = random() * list.totalweight;
        if (weight == 0) continue;
        var sum: f32 = 0;
        var other = list.first;
        const chosen = while (other) |s| : (other = s.next) {
            sum += s.weight;
            if (weight < sum) break s;
        } else continue;
        other = list.first;
        while (other) |s| : (other = s.next) {
            if (s != chosen) replaceWords(string, size, span(s.string), span(chosen.string));
        }
    }
}

/// one synonym for each word of a player's message
fn replaceReplySynonyms(string: Str, size: usize, context: c_ulong) void {
    // (a byte past 127 is white space here, as a signed char in the C)
    const isSpace = struct {
        fn f(ch: u8) bool {
            return @as(i8, @bitCast(ch)) <= ' ';
        }
    }.f;
    var at: usize = 0;
    while (true) {
        while (string[at] != 0 and isSpace(string[at])) at += 1;
        if (string[at] == 0) return;
        var lists = synonyms;
        word: while (lists) |list| : (lists = list.next) {
            if (list.context & context == 0) continue;
            const first = span(list.first.?.string);
            var other = list.first.?.next;
            while (other) |s| : (other = s.next) {
                const synonym = span(s.string);
                const text = span(string + at);
                if (findWord(text, synonym) != 0) continue;
                if (findWord(text, first) == 0) continue;
                if (replaceAt(string, size, at, synonym.len, first)) break :word;
            }
        }
        while (string[at] != 0 and !isSpace(string[at])) at += 1;
    }
}

// ---- a chat line, and random strings ----

/// Reads strings, variables and random strings up to a ; into one message.
fn loadChatMessage(source: Source, message: *[MAX_MESSAGE]u8) Bad![:0]const u8 {
    var token: Token = undefined;
    var n: usize = 0;
    message[0] = 0;
    while (true) {
        try expectAny(source, &token);
        var number: [32]u8 = undefined;
        // (a variable or random string takes 7 at least, as in the C)
        const kind: u8, const text: []const u8 = if (token.type == c.TT_STRING)
            .{ 0, unquoted(&token) }
        else if (isInteger(&token))
            .{ 'v', std.fmt.bufPrint(&number, "{d}", .{@as(c_long, @bitCast(token.intvalue))}) catch unreachable }
        else if (token.type == c.TT_NAME)
            .{ 'r', span(&token.string) }
        else {
            c.SourceError(source, str("unknown message component %s\n"), &token.string);
            return error.Bad;
        };
        if (MAX_MESSAGE < n + (if (kind == 0) text.len + 1 else @max(7, text.len + 4))) {
            c.SourceError(source, str("chat message too long\n"));
            return error.Bad;
        }
        if (kind != 0) {
            message[n..][0..2].* = .{ ESC, kind };
            n += 2;
        }
        @memcpy(message[n..][0..text.len], text);
        n += text.len;
        if (kind != 0) {
            message[n] = ESC;
            n += 1;
        }
        message[n] = 0;
        if (check(source, ";")) return message[0..n :0];
        try expect(source, ",");
    }
}

fn loadRandomStrings(filename: [*c]u8) ?*RandomList {
    var list: ?*RandomList = null;
    var block: Block = .{};
    for (0..2) |pass| {
        if (pass != 0) block = .{ .base = if (block.size == 0) null else @ptrCast(c.GetClearedHunkMemory(cast(c_ulong, block.size))) };
        const source = load(filename) orelse return null;
        defer c.FreeSource(source);
        list = parseRandomStrings(source, &block) catch return null;
    }
    c.botimport.Print.?(c.PRT_MESSAGE, str("loaded %s\n"), filename);
    return list;
}

fn parseRandomStrings(source: Source, block: *Block) Bad!?*RandomList {
    var token: Token = undefined;
    var message: [MAX_MESSAGE]u8 = undefined;
    var list: ?*RandomList = null;
    var end = &list;
    while (c.PC_ReadToken(source, &token) != 0) {
        if (token.type != c.TT_NAME) {
            c.SourceError(source, str("unknown random %s"), &token.string);
            return error.Bad;
        }
        const strings = block.item(RandomList);
        const name = block.string(span(&token.string));
        if (strings) |r| {
            r.* = .{ .string = name.?, .numstrings = 0, .first = null, .next = null };
            end.* = r;
            end = &r.next;
        }
        try expect(source, "=");
        try expect(source, "{");
        while (!check(source, "}")) {
            const text = try loadChatMessage(source, &message);
            const item = block.item(RandomString);
            const string = block.string(text);
            if (item) |s| {
                s.* = .{ .string = string.?, .next = strings.?.first };
                strings.?.first = s;
                strings.?.numstrings += 1;
            }
        }
    }
    return list;
}

fn randomString(name: []const u8) ?[:0]const u8 {
    var at = randomstrings;
    while (at) |list| : (at = list.next) {
        if (!std.mem.eql(u8, span(list.string), name)) continue;
        var i = oneOf(list.numstrings);
        var string = list.first;
        while (string) |s| : (string = s.next) {
            i -= 1;
            if (i < 0) return span(s.string);
        }
    }
    return null;
}

// ---- match templates ----

fn freeMatchPieces(pieces: ?*MatchPiece) void {
    var at = pieces;
    while (at) |piece| {
        at = piece.next;
        var string = piece.first;
        while (string) |s| {
            string = s.next;
            c.FreeMemory(s);
        }
        c.FreeMemory(piece);
    }
}

/// strings (any of some, by |) and variables up to an end; null at the end of
/// the file
fn loadMatchPieces(source: Source, comptime endtoken: []const u8) Bad!?*MatchPiece {
    var token: Token = undefined;
    var pieces: ?*MatchPiece = null;
    errdefer freeMatchPieces(pieces);
    var end = &pieces;
    var lastwasvariable = false;
    while (c.PC_ReadToken(source, &token) != 0) {
        if (isInteger(&token)) {
            const variable = intOf(&token);
            if (variable < 0 or c.MAX_MATCHVARIABLES <= variable) {
                c.SourceError(source, str("can't have more than %d match variables\n"), @as(c_int, c.MAX_MATCHVARIABLES));
                return error.Bad;
            }
            if (lastwasvariable) {
                c.SourceError(source, str("not allowed to have adjacent variables\n"));
                return error.Bad;
            }
            lastwasvariable = true;
            const piece = hunk(MatchPiece, 0);
            piece.* = .{ .type = MT_VARIABLE, .first = null, .variable = variable, .next = null };
            end.* = piece;
            end = &piece.next;
        } else if (token.type == c.TT_STRING) {
            const piece = hunk(MatchPiece, 0);
            piece.* = .{ .type = MT_STRING, .first = null, .variable = 0, .next = null };
            end.* = piece;
            end = &piece.next;
            var laststring = &piece.first;
            var empty = false;
            while (true) {
                if (piece.first != null) try expectType(source, c.TT_STRING, 0, &token);
                const s = unquoted(&token);
                const string = hunkWithString(MatchString, "string", s);
                if (s.len == 0) empty = true;
                laststring.* = string;
                laststring = &string.next;
                if (!check(source, "|")) break;
            }
            // (an empty string may be nothing between two variables)
            if (!empty) lastwasvariable = false;
        } else {
            c.SourceError(source, str("invalid token %s\n"), &token.string);
            return error.Bad;
        }
        if (check(source, endtoken)) break;
        try expect(source, ",");
    }
    return pieces;
}

fn freeMatchTemplates(templates: ?*MatchTemplate) void {
    var at = templates;
    while (at) |mt| {
        at = mt.next;
        freeMatchPieces(mt.first);
        c.FreeMemory(mt);
    }
}

fn loadMatchTemplates(matchfile: [*c]u8) ?*MatchTemplate {
    var templates: ?*MatchTemplate = null;
    {
        const source = load(matchfile) orelse return null;
        defer c.FreeSource(source);
        parseMatchTemplates(source, &templates) catch {
            freeMatchTemplates(templates);
            return null;
        };
    }
    c.botimport.Print.?(c.PRT_MESSAGE, str("loaded %s\n"), matchfile);
    return templates;
}

fn parseMatchTemplates(source: Source, templates: *?*MatchTemplate) Bad!void {
    var token: Token = undefined;
    var end = templates;
    while (c.PC_ReadToken(source, &token) != 0) {
        if (!isInteger(&token)) {
            c.SourceError(source, str("expected integer, found %s\n"), &token.string);
            return error.Bad;
        }
        const context = token.intvalue;
        try expect(source, "{");
        while (c.PC_ReadToken(source, &token) != 0) {
            if (eql(&token, "}")) break;
            c.PC_UnreadLastToken(source);
            const mt = hunk(MatchTemplate, 0);
            mt.* = .{ .context = context, .type = 0, .subtype = 0, .first = null, .next = null };
            end.* = mt;
            end = &mt.next;
            mt.first = try loadMatchPieces(source, "=") orelse return error.Bad;
            try expect(source, "(");
            try expectType(source, c.TT_NUMBER, c.TT_INTEGER, &token);
            mt.type = intOf(&token);
            try expect(source, ",");
            try expectType(source, c.TT_NUMBER, c.TT_INTEGER, &token);
            mt.subtype = intOf(&token);
            try expect(source, ")");
            try expect(source, ";");
        }
    }
}

fn offsetOf(v: *const c.bot_matchvariable_t) u8 {
    return @bitCast(v.offset);
}

/// Matches a string with a template and sets where its variables are (also
/// when it doesn't match in the end).
fn stringsMatch(pieces: ?*MatchPiece, match: *Match) bool {
    const text = span(&match.string);
    var at: usize = 0;
    // the variable that runs up to the next string
    var open: ?*c.bot_matchvariable_t = null;
    var next = pieces;
    while (next) |piece| : (next = piece.next) {
        if (piece.type == MT_STRING) {
            var string = piece.first;
            at = while (string) |ms| : (string = ms.next) {
                const s = span(ms.string);
                if (s.len == 0) break at;
                const i = find(text[at..], s) orelse continue;
                if (open) |v| {
                    v.length = cast(c_int, at + i) - offsetOf(v);
                    open = null;
                    break at + i + s.len;
                }
                if (i == 0) break at + s.len;
            } else return false;
        } else if (piece.type == MT_VARIABLE) {
            open = &match.variables[cast(usize, piece.variable)];
            open.?.offset = @bitCast(@as(u8, @truncate(at)));
        }
    }
    if (open) |v| {
        v.length = cast(c_int, text.len) - offsetOf(v);
        return true;
    }
    return at == text.len;
}

export fn BotFindMatch(string: [*c]u8, match: *Match, context: c_ulong) c_int {
    c.Q_strncpyz(&match.string, string, MAX_MESSAGE);
    var n = span(&match.string).len;
    while (n != 0 and match.string[n - 1] == '\n') {
        n -= 1;
        match.string[n] = 0;
    }
    var at = matchtemplates;
    while (at) |mt| : (at = mt.next) {
        if (mt.context & context == 0) continue;
        for (&match.variables) |*v| v.offset = @bitCast(@as(u8, NOMATCH));
        if (stringsMatch(mt.first, match)) {
            match.type = mt.type;
            match.subtype = mt.subtype;
            return c.qtrue;
        }
    }
    return c.qfalse;
}

export fn BotMatchVariable(match: *Match, variable: c_int, buf: [*c]u8, size: c_int) void {
    if (size <= 0) return;
    buf[0] = 0;
    if (variable < 0 or c.MAX_MATCHVARIABLES <= variable) {
        c.botimport.Print.?(c.PRT_FATAL, str("BotMatchVariable: variable out of range\n"));
        return;
    }
    // (the match may come from the game: read inside its string)
    const v = &match.variables[cast(usize, variable)];
    const offset = offsetOf(v);
    if (offset == NOMATCH or v.length < 0) return;
    const n = @min(cast(usize, size) - 1, cast(usize, v.length), MAX_MESSAGE - 1 - @as(usize, offset));
    _ = c.strncpy(buf, &match.string[offset], n);
    buf[n] = 0;
}

// ---- are the random strings used there ----

const Missing = extern struct { string: Str, next: ?*Missing };

fn checkIntegrity(message: Str, missing: *?*Missing) void {
    const text = span(message);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != ESC) {
            i += 1;
            continue;
        }
        i += 1;
        switch (message[i]) {
            'v' => _ = escaped(text, &i),
            'r' => {
                const name = escaped(text, &i);
                if (randomString(name) != null) continue;
                var at = missing.*;
                const known = while (at) |m| : (at = m.next) {
                    if (std.mem.eql(u8, span(m.string), name)) break true;
                } else false;
                if (known) continue;
                var buf: [MAX_MESSAGE]u8 = undefined;
                @memcpy(buf[0..name.len], name);
                buf[name.len] = 0;
                c.Log_Write(str("%s = {\"%s\"} //MISSING RANDOM\r\n"), &buf, &buf);
                const block: [*]u8 = @ptrCast(c.GetClearedMemory(cast(c_ulong, @sizeOf(Missing) + name.len + 1)).?);
                const m: *Missing = @ptrCast(@alignCast(block));
                @memcpy(block[@sizeOf(Missing)..][0..name.len], name);
                m.* = .{ .string = @ptrCast(block + @sizeOf(Missing)), .next = missing.* };
                missing.* = m;
            },
            else => c.botimport.Print.?(c.PRT_FATAL, str("BotCheckChatMessageIntegrety: message \"%s\" invalid escape char\n"), message),
        }
    }
}

/// what is between a v or r and the escape character that ends it; steps past
/// that
fn escaped(text: []const u8, at: *usize) []const u8 {
    const start = at.* + 1;
    const end = std.mem.findScalarPos(u8, text, start, ESC) orelse text.len;
    at.* = @min(end + 1, text.len);
    return text[start..end];
}

fn freeMissing(missing: ?*Missing) void {
    var at = missing;
    while (at) |m| {
        at = m.next;
        c.FreeMemory(m);
    }
}

fn checkMessages(first: ?*ChatMessage, missing: *?*Missing) void {
    var at = first;
    while (at) |m| : (at = m.next) checkIntegrity(m.text, missing);
}

// ---- reply chats ----

fn freeReplyChats(chats: ?*ReplyChat) void {
    var at = chats;
    while (at) |chat| {
        at = chat.next;
        var keys = chat.keys;
        while (keys) |key| {
            keys = key.next;
            freeMatchPieces(key.match);
            if (key.string) |s| c.FreeMemory(s);
            c.FreeMemory(key);
        }
        var messages = chat.first;
        while (messages) |m| {
            messages = m.next;
            c.FreeMemory(m);
        }
        c.FreeMemory(chat);
    }
}

/// Warns of keys that can't go together.
fn checkKeys(source: Source, keys: ?*ReplyKey) void {
    var allprefixed = true;
    var hasvariables = false;
    var hasstring = false;
    var next = keys;
    while (next) |key| : (next = key.next) {
        const flags = key.flags;
        if (flags & (KEY_AND | KEY_NOT) == 0) {
            allprefixed = false;
            if (flags & KEY_VARIABLES != 0) {
                var piece = key.match;
                while (piece) |p| : (piece = p.next) hasvariables = hasvariables or p.type == MT_VARIABLE;
            } else if (flags & KEY_STRING != 0) hasstring = true;
        } else if (flags & KEY_STRING != 0) {
            var others = keys;
            while (others) |other| : (others = other.next) {
                if (other == key or other.flags & KEY_NOT != 0) continue;
                if (flags & KEY_AND != 0) checkRoom(source, key.string.?, other) else checkInside(source, key.string.?, other);
            }
        }
    }
    if (allprefixed) c.SourceWarning(source, str("all keys have a & or ! prefix"));
    if (hasvariables and hasstring) {
        c.SourceWarning(source, str("variables from the match template(s) could be invalid when outputting one of the chat messages"));
    }
}

/// is there room for a string that must be there in a template: a variable,
/// or a string with it inside
fn checkRoom(source: Source, string: Str, other: *ReplyKey) void {
    if (other.flags & KEY_VARIABLES == 0) return;
    var piece = other.match;
    while (piece) |p| : (piece = p.next) {
        if (p.type == MT_VARIABLE) return;
        var at = p.first;
        while (at) |ms| : (at = ms.next) {
            if (find(span(ms.string), span(string)) != null) return;
        }
    }
    c.SourceWarning(source, str("one of the match templates does not leave space for the key %s with the & prefix"), string);
}

/// is a string that may not be there inside another key
fn checkInside(source: Source, string: Str, other: *ReplyKey) void {
    if (other.flags & KEY_STRING != 0) {
        if (find(span(other.string.?), span(string)) != null) {
            c.SourceWarning(source, str("the key %s with prefix ! is inside the key %s"), string, other.string.?);
        }
        return;
    }
    if (other.flags & KEY_VARIABLES == 0) return;
    var piece = other.match;
    while (piece) |p| : (piece = p.next) {
        var at = p.first;
        while (at) |ms| : (at = ms.next) {
            if (find(span(ms.string), span(string)) != null) {
                c.SourceWarning(source, str("the key %s with prefix ! is inside the match template string %s"), string, ms.string);
            }
        }
    }
}

fn loadReplyChats(filename: [*c]u8) ?*ReplyChat {
    var chats: ?*ReplyChat = null;
    {
        const source = load(filename) orelse return null;
        defer c.FreeSource(source);
        parseReplyChats(source, &chats) catch {
            freeReplyChats(chats);
            return null;
        };
    }
    c.botimport.Print.?(c.PRT_MESSAGE, str("loaded %s\n"), filename);
    if (c.bot_developer != 0) {
        var missing: ?*Missing = null;
        var at = chats;
        while (at) |chat| : (at = chat.next) checkMessages(chat.first, &missing);
        freeMissing(missing);
    }
    if (chats == null) c.botimport.Print.?(c.PRT_MESSAGE, str("no rchats\n"));
    return chats;
}

fn parseReplyChats(source: Source, chats: *?*ReplyChat) Bad!void {
    var token: Token = undefined;
    var message: [MAX_MESSAGE]u8 = undefined;
    while (c.PC_ReadToken(source, &token) != 0) {
        if (!eql(&token, "[")) {
            c.SourceError(source, str("expected [, found %s"), &token.string);
            return error.Bad;
        }
        const chat = hunk(ReplyChat, 0);
        chat.* = .{ .keys = null, .priority = 0, .numchatmessages = 0, .first = null, .next = chats.* };
        chats.* = chat;
        while (true) {
            const key = hunk(ReplyKey, 0);
            key.* = .{ .flags = 0, .string = null, .match = null, .next = chat.keys };
            chat.keys = key;
            try parseKey(source, key);
            _ = check(source, ",");
            if (check(source, "]")) break;
        }
        checkKeys(source, chat.keys);
        try expect(source, "=");
        try expectType(source, c.TT_NUMBER, 0, &token);
        chat.priority = cast(f32, token.floatvalue);
        try expect(source, "{");
        while (!check(source, "}")) {
            const m = hunkWithString(ChatMessage, "text", try loadChatMessage(source, &message));
            m.time = -2 * RECENTTIME;
            m.next = chat.first;
            chat.first = m;
            chat.numchatmessages += 1;
        }
    }
}

fn parseKey(source: Source, key: *ReplyKey) Bad!void {
    var token: Token = undefined;
    if (check(source, "&")) key.flags |= KEY_AND else if (check(source, "!")) key.flags |= KEY_NOT;
    if (check(source, "name")) {
        key.flags |= KEY_NAME;
    } else if (check(source, "female")) {
        key.flags |= KEY_FEMALE;
    } else if (check(source, "male")) {
        key.flags |= KEY_MALE;
    } else if (check(source, "it")) {
        key.flags |= KEY_GENDERLESS;
    } else if (check(source, "(")) {
        key.flags |= KEY_VARIABLES;
        key.match = try loadMatchPieces(source, ")") orelse return error.Bad;
    } else if (check(source, "<")) {
        key.flags |= KEY_BOTNAMES;
        // the names with a \ between them
        var names: [MAX_MESSAGE]u8 = undefined;
        var n: usize = 0;
        while (true) {
            const s = try expectString(source, &token);
            if (names.len < n + s.len + 2) {
                c.SourceError(source, str("too many bot names\n"));
                return error.Bad;
            }
            if (n != 0) {
                names[n] = '\\';
                n += 1;
            }
            @memcpy(names[n..][0..s.len], s);
            n += s.len;
            if (!check(source, ",")) break;
        }
        try expect(source, ">");
        key.string = hunkString(names[0..n]);
    } else {
        key.flags |= KEY_STRING;
        key.string = hunkString(try expectString(source, &token));
    }
}

fn hunkString(s: []const u8) Str {
    const p: [*]u8 = @ptrCast(c.GetClearedHunkMemory(cast(c_ulong, s.len + 1)).?);
    @memcpy(p[0..s.len], s);
    return @ptrCast(p);
}

// ---- a bot's chat lines ----

fn loadInitialChat(chatfile: [*c]u8, chatname: [*c]u8) ?*Chat {
    const print = c.botimport.Print.?;
    var chat: ?*Chat = null;
    var block: Block = .{};
    var found = false;
    for (0..2) |pass| {
        if (pass != 0) block = .{ .base = @ptrCast(c.GetClearedMemory(cast(c_ulong, block.size)).?) };
        {
            const source = load(chatfile) orelse return null;
            defer c.FreeSource(source);
            chat = block.item(Chat);
            parseInitialChat(source, chatname, &block, chat, &found) catch return null;
        }
        if (!found) {
            print(c.PRT_ERROR, str("couldn't find chat %s in %s\n"), chatname, chatfile);
            return null;
        }
    }
    print(c.PRT_MESSAGE, str("loaded %s from %s\n"), chatname, chatfile);
    if (c.bot_developer != 0) {
        var missing: ?*Missing = null;
        var at = chat.?.types;
        while (at) |t| : (at = t.next) checkMessages(t.first, &missing);
        freeMissing(missing);
    }
    return chat;
}

fn parseInitialChat(source: Source, chatname: [*c]u8, block: *Block, chat: ?*Chat, found: *bool) Bad!void {
    var token: Token = undefined;
    while (c.PC_ReadToken(source, &token) != 0) {
        if (!eql(&token, "chat")) {
            c.SourceError(source, str("unknown definition %s\n"), &token.string);
            return error.Bad;
        }
        const name = try expectString(source, &token);
        try expect(source, "{");
        if (c.Q_stricmp(name.ptr, chatname) == 0) {
            found.* = true;
            while (true) {
                try expectAny(source, &token);
                if (eql(&token, "}")) break;
                if (!eql(&token, "type")) {
                    c.SourceError(source, str("expected type found %s\n"), &token.string);
                    return error.Bad;
                }
                try parseChatType(source, block, chat);
            }
        } else {
            var indent: usize = 1;
            while (indent != 0) {
                try expectAny(source, &token);
                if (eql(&token, "{")) indent += 1 else if (eql(&token, "}")) indent -= 1;
            }
        }
    }
}

fn parseChatType(source: Source, block: *Block, chat: ?*Chat) Bad!void {
    var token: Token = undefined;
    var message: [MAX_MESSAGE]u8 = undefined;
    try expectType(source, c.TT_STRING, 0, &token);
    try expect(source, "{");
    c.StripDoubleQuotes(&token.string);
    const chattype = block.item(ChatType);
    if (chattype) |t| {
        t.numchatmessages = 0;
        c.Q_strncpyz(&t.name, &token.string, t.name.len);
        t.first = null;
        t.next = chat.?.types;
        chat.?.types = t;
    }
    while (!check(source, "}")) {
        const text = try loadChatMessage(source, &message);
        const item = block.item(ChatMessage);
        const string = block.string(text);
        if (item) |m| {
            m.* = .{ .text = string.?, .time = -2 * RECENTTIME, .next = chattype.?.first };
            chattype.?.first = m;
            chattype.?.numchatmessages += 1;
        }
    }
}

fn isKept(chat: *Chat) bool {
    for (kept) |k| {
        if (k != null and k.?.chat == chat) return true;
    }
    return false;
}

fn freeChatFile(cs: *ChatState) void {
    if (cs.chat) |chat| {
        if (!isKept(chat)) c.FreeMemory(chat);
    }
    cs.chat = null;
}

export fn BotLoadChatFile(chatstate: c_int, chatfile: [*c]u8, chatname: [*c]u8) c_int {
    const print = c.botimport.Print.?;
    const cs = fromHandle(chatstate) orelse return c.BLERR_CANNOTLOADICHAT;
    freeChatFile(cs);
    const keep = !libVar("bot_reloadcharacters");
    var slot: ?*?*Kept = null;
    if (keep) {
        for (&kept) |*k| {
            const known = k.* orelse {
                if (slot == null) slot = k;
                continue;
            };
            if (c.strcmp(chatfile, &known.filename) == 0 and c.strcmp(chatname, &known.chatname) == 0) {
                cs.chat = known.chat;
                return c.BLERR_NOERROR;
            }
        }
        if (slot == null) {
            print(c.PRT_FATAL, str("ichatdata table full; couldn't load chat %s from %s\n"), chatname, chatfile);
            return c.BLERR_CANNOTLOADICHAT;
        }
    }
    cs.chat = loadInitialChat(chatfile, chatname) orelse {
        print(c.PRT_FATAL, str("couldn't load chat %s from %s\n"), chatname, chatfile);
        return c.BLERR_CANNOTLOADICHAT;
    };
    if (keep) {
        const k: *Kept = @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(Kept)).?));
        k.chat = cs.chat;
        c.Q_strncpyz(&k.chatname, chatname, k.chatname.len);
        c.Q_strncpyz(&k.filename, chatfile, k.filename.len);
        slot.?.* = k;
    }
    return c.BLERR_NOERROR;
}

// ---- putting a message together ----

/// Puts the variables and random strings in a message.  True with a random
/// string in it, which may have more to put in.
fn expandMessage(cs: *ChatState, message: Str, mcontext: c_ulong, match: *Match, vcontext: c_ulong, reply: bool) bool {
    const print = c.botimport.Print.?;
    const out = &cs.message;
    const text = span(message);
    var expansion = false;
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != ESC) {
            if (len == out.len - 1) {
                print(c.PRT_ERROR, str("BotConstructChat: message \"%s\" too long\n"), message);
                break;
            }
            out[len] = text[i];
            len += 1;
            i += 1;
            continue;
        }
        i += 1;
        // (whatever is wrong with it, the message ends where it got to)
        out[len] = 0;
        switch (message[i]) {
            'v' => {
                // (a player's text may have an escape character: not only
                // digits)
                var num: c_int = 0;
                for (escaped(text, &i)) |ch| num = num *% 10 +% @as(i8, @bitCast(ch)) -% '0';
                if (num < 0 or c.MAX_MATCHVARIABLES <= num) {
                    print(c.PRT_ERROR, str("BotConstructChat: message %s variable %d out of range\n"), message, num);
                    return false;
                }
                const v = &match.variables[cast(usize, num)];
                const offset = offsetOf(v);
                if (offset == NOMATCH) continue;
                // (its length may be of an earlier match)
                const value = span(@as([*c]const u8, &match.string) + offset);
                const n = @min(value.len, cast(usize, @max(@as(c_int, 0), v.length)));
                var buf: [MAX_MESSAGE]u8 = undefined;
                @memcpy(buf[0..n], value[0..n]);
                buf[n] = 0;
                if (reply) replaceReplySynonyms(@ptrCast(&buf), buf.len, vcontext) else BotReplaceSynonyms(&buf, buf.len, vcontext);
                const s = span(&buf);
                if (out.len <= len + s.len) {
                    print(c.PRT_ERROR, str("BotConstructChat: message %s too long\n"), message);
                    return false;
                }
                @memcpy(out[len..][0..s.len], s);
                len += s.len;
            },
            'r' => {
                var name: [MAX_MESSAGE:0]u8 = undefined;
                const e = escaped(text, &i);
                @memcpy(name[0..e.len], e);
                name[e.len] = 0;
                const s = randomString(e) orelse {
                    print(c.PRT_ERROR, str("BotConstructChat: unknown random string %s\n"), &name);
                    return false;
                };
                if (out.len <= len + s.len) {
                    print(c.PRT_ERROR, str("BotConstructChat: message \"%s\" too long\n"), message);
                    return false;
                }
                @memcpy(out[len..][0..s.len], s);
                len += s.len;
                expansion = true;
            },
            else => print(c.PRT_FATAL, str("BotConstructChat: message \"%s\" invalid escape char\n"), message),
        }
    }
    out[len] = 0;
    replaceWeightedSynonyms(@ptrCast(out), out.len, mcontext);
    return expansion;
}

fn constructMessage(cs: *ChatState, message: Str, mcontext: c_ulong, match: *Match, vcontext: c_ulong, reply: bool) void {
    var from: [MAX_MESSAGE]u8 = undefined;
    _ = c.strcpy(&from, message);
    for (0..10) |_| {
        if (!expandMessage(cs, @ptrCast(&from), mcontext, match, vcontext, reply)) return;
        from = cs.message;
    }
    c.botimport.Print.?(c.PRT_WARNING, str("too many expansions in chat message\n"));
    c.botimport.Print.?(c.PRT_WARNING, str("%s\n"), &cs.message);
}

/// how many messages weren't used lately
fn numUnused(first: ?*ChatMessage) c_int {
    var n: c_int = 0;
    var at = first;
    while (at) |m| : (at = m.next) {
        if (m.time <= c.AAS_Time()) n += 1;
    }
    return n;
}
/// one of those n; with none, the first message
fn chooseMessage(first: ?*ChatMessage, n: c_int) ?*ChatMessage {
    var i = oneOf(n);
    var at = first;
    while (at) |m| : (at = m.next) {
        if (n != 0 and c.AAS_Time() < m.time) continue;
        i -= 1;
        if (i < 0) return m;
    }
    return null;
}

fn chooseInitialMessage(cs: *ChatState, name: [*c]u8) ?Str {
    var types = cs.chat.?.types;
    while (types) |t| : (types = t.next) {
        if (c.Q_stricmp(&t.name, name) != 0) continue;
        const n = numUnused(t.first);
        if (n != 0) {
            const m = chooseMessage(t.first, n) orelse return null;
            m.time = c.AAS_Time() + RECENTTIME;
            return m.text;
        }
        // all used lately: the longest ago
        var best: ?*ChatMessage = null;
        var besttime: f32 = 0;
        var at = t.first;
        while (at) |m| : (at = m.next) {
            if (besttime == 0 or m.time < besttime) {
                best = m;
                besttime = m.time;
            }
        }
        return if (best) |m| m.text else null;
    }
    return null;
}

export fn BotNumInitialChats(chatstate: c_int, name: [*c]u8) c_int {
    const cs = fromHandle(chatstate) orelse return 0;
    const chat = cs.chat orelse return 0;
    var types = chat.types;
    while (types) |t| : (types = t.next) {
        if (c.Q_stricmp(&t.name, name) != 0) continue;
        if (libVar("bot_testichat")) {
            c.botimport.Print.?(c.PRT_MESSAGE, str("%s has %d chat lines\n"), name, t.numchatmessages);
            c.botimport.Print.?(c.PRT_MESSAGE, str("-------------------\n"));
        }
        return t.numchatmessages;
    }
    return 0;
}

/// Adds the game's variables after the text matched.
fn appendVariables(match: *Match, vars: [c.MAX_MATCHVARIABLES][*c]u8) void {
    var at = span(&match.string).len;
    for (vars, &match.variables) |value, *v| {
        if (value == null) continue;
        c.Q_strcat(&match.string, MAX_MESSAGE, value);
        v.offset = @bitCast(@as(u8, @truncate(at)));
        const end = span(&match.string).len;
        v.length = cast(c_int, end - at);
        at = end;
    }
}

export fn BotInitialChat(chatstate: c_int, name: [*c]u8, mcontext: c_int, var0: [*c]u8, var1: [*c]u8, var2: [*c]u8, var3: [*c]u8, var4: [*c]u8, var5: [*c]u8, var6: [*c]u8, var7: [*c]u8) void {
    const cs = fromHandle(chatstate) orelse return;
    if (cs.chat == null) return;
    const message = chooseInitialMessage(cs, name) orelse return;
    var match = std.mem.zeroes(Match);
    appendVariables(&match, .{ var0, var1, var2, var3, var4, var5, var6, var7 });
    constructMessage(cs, message, contextOf(mcontext), &match, 0, false);
}

/// (a negative int has all the bits above it)
fn contextOf(context: c_int) c_ulong {
    return @bitCast(@as(c_long, context));
}

fn keyFits(cs: *ChatState, key: *ReplyKey, message: [*c]u8, match: *Match) bool {
    const flags = key.flags;
    const name = span(&cs.name);
    if (flags & KEY_NAME != 0) return find(span(message), name) != null;
    if (flags & KEY_BOTNAMES != 0) return find(span(key.string.?), name) != null;
    if (flags & KEY_FEMALE != 0) return cs.gender == c.CHAT_GENDERFEMALE;
    if (flags & KEY_MALE != 0) return cs.gender == c.CHAT_GENDERMALE;
    if (flags & KEY_GENDERLESS != 0) return cs.gender == c.CHAT_GENDERLESS;
    if (flags & KEY_VARIABLES != 0) return stringsMatch(key.match, match);
    return findWord(span(message), span(key.string.?)) != null;
}

/// Every & key, no ! key, and one of the others.
fn replyFits(cs: *ChatState, chat: *ReplyChat, message: [*c]u8, match: *Match) bool {
    var found = false;
    var at = chat.keys;
    while (at) |key| : (at = key.next) {
        const fits = keyFits(cs, key, message, match);
        if (key.flags & KEY_AND != 0) {
            if (!fits) return false;
        } else if (key.flags & KEY_NOT != 0) {
            if (fits) return false;
        } else if (fits) found = true;
    }
    return found;
}

export fn BotReplyChat(chatstate: c_int, message: [*c]u8, mcontext: c_int, vcontext: c_int, var0: [*c]u8, var1: [*c]u8, var2: [*c]u8, var3: [*c]u8, var4: [*c]u8, var5: [*c]u8, var6: [*c]u8, var7: [*c]u8) c_int {
    const cs = fromHandle(chatstate) orelse return c.qfalse;
    var match = std.mem.zeroes(Match);
    c.Q_strncpyz(&match.string, message, MAX_MESSAGE);
    var bestmatch: Match = undefined;
    var best: ?*ReplyChat = null;
    var bestmessage: *ChatMessage = undefined;
    // (a whole number, as in the C)
    var bestpriority: c_int = -1;
    var at = replychats;
    while (at) |chat| : (at = chat.next) {
        if (!replyFits(cs, chat, message, &match)) continue;
        if (chat.priority <= cast(f32, bestpriority)) continue;
        const m = chooseMessage(chat.first, numUnused(chat.first)) orelse continue;
        bestmatch = match;
        best = chat;
        bestmessage = m;
        bestpriority = toInt(chat.priority);
    }
    const chat = best orelse return c.qfalse;
    appendVariables(&bestmatch, .{ var0, var1, var2, var3, var4, var5, var6, var7 });
    if (libVar("bot_testrchat")) {
        var messages = chat.first;
        while (messages) |m| : (messages = m.next) {
            constructMessage(cs, m.text, contextOf(mcontext), &bestmatch, contextOf(vcontext), true);
            removeTildes(@ptrCast(&cs.message));
            c.botimport.Print.?(c.PRT_MESSAGE, str("%s\n"), &cs.message);
        }
    } else {
        bestmessage.time = c.AAS_Time() + RECENTTIME;
        constructMessage(cs, bestmessage.text, contextOf(mcontext), &bestmatch, contextOf(vcontext), true);
    }
    return c.qtrue;
}

// ---- the message put together ----

export fn BotChatLength(chatstate: c_int) c_int {
    const cs = fromHandle(chatstate) orelse return 0;
    return cast(c_int, span(&cs.message).len);
}

export fn BotEnterChat(chatstate: c_int, clientto: c_int, sendto: c_int) void {
    const cs = fromHandle(chatstate) orelse return;
    if (cs.message[0] == 0) return;
    removeTildes(@ptrCast(&cs.message));
    if (libVar("bot_testichat")) {
        c.botimport.Print.?(c.PRT_MESSAGE, str("%s\n"), &cs.message);
    } else c.EA_Command(cs.client, switch (sendto) {
        c.CHAT_TEAM => c.va(str("say_team %s"), &cs.message),
        c.CHAT_TELL => c.va(str("tell %d %s"), clientto, &cs.message),
        else => c.va(str("say %s"), &cs.message),
    });
    cs.message[0] = 0;
}

export fn BotGetChatMessage(chatstate: c_int, buf: [*c]u8, size: c_int) void {
    const cs = fromHandle(chatstate) orelse return;
    if (size <= 0) return;
    removeTildes(@ptrCast(&cs.message));
    const n = cast(usize, size - 1);
    _ = c.strncpy(buf, &cs.message, n);
    buf[n] = 0;
    cs.message[0] = 0;
}

export fn BotSetChatGender(chatstate: c_int, gender: c_int) void {
    const cs = fromHandle(chatstate) orelse return;
    cs.gender = switch (gender) {
        c.CHAT_GENDERFEMALE, c.CHAT_GENDERMALE => gender,
        else => c.CHAT_GENDERLESS,
    };
}

export fn BotSetChatName(chatstate: c_int, name: [*c]u8, client: c_int) void {
    const cs = fromHandle(chatstate) orelse return;
    cs.client = client;
    cs.name = @splat(0);
    _ = c.strncpy(&cs.name, name, cs.name.len - 1);
}

// ---- states, start and end ----

export fn BotAllocChatState() c_int {
    for (botchatstates[1..], 1..) |*cs, i| {
        if (cs.* != null) continue;
        cs.* = @ptrCast(@alignCast(c.GetClearedMemory(@sizeOf(ChatState))));
        return cast(c_int, i);
    }
    return 0;
}

export fn BotFreeChatState(handle: c_int) void {
    const cs = fromHandle(handle) orelse return;
    freeChatFile(cs);
    while (cs.first) |m| {
        cs.first = m.next;
        freeConsoleMessage(m);
    }
    c.FreeMemory(cs);
    botchatstates[cast(usize, handle)] = null;
}

export fn BotSetupChatAI() c_int {
    synonyms = loadSynonyms(c.LibVarString(str("synfile"), str("syn.c")));
    randomstrings = loadRandomStrings(c.LibVarString(str("rndfile"), str("rnd.c")));
    matchtemplates = loadMatchTemplates(c.LibVarString(str("matchfile"), str("match.c")));
    if (c.LibVarValue(str("nochat"), str("0")) == 0) {
        replychats = loadReplyChats(c.LibVarString(str("rchatfile"), str("rchat.c")));
    }
    initConsoleMessageHeap();
    return c.BLERR_NOERROR;
}

export fn BotShutdownChatAI() void {
    for (botchatstates, 0..) |cs, i| {
        if (cs != null) BotFreeChatState(cast(c_int, i));
    }
    for (&kept) |*k| {
        const known = k.* orelse continue;
        c.FreeMemory(known.chat);
        c.FreeMemory(known);
        k.* = null;
    }
    if (consolemessageheap) |heap| c.FreeMemory(heap);
    consolemessageheap = null;
    freeconsolemessages = null;
    freeMatchTemplates(matchtemplates);
    matchtemplates = null;
    if (randomstrings) |list| c.FreeMemory(list);
    randomstrings = null;
    if (synonyms) |list| c.FreeMemory(list);
    synonyms = null;
    freeReplyChats(replychats);
    replychats = null;
}
