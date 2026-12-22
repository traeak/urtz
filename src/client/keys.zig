//! Keys, bindings and the edit fields: Zig replacement for
//! code/client/cl_keys.c.  The system's key and char events (CL_KeyEvent,
//! CL_CharEvent) go to the console, the ui, the cgame, the chat line or
//! the key's binding (a +command gets the key and time, and its -command
//! on release); the edit fields (the console line, the chat line) take
//! typing, paste, history and completion; bind, unbind, unbindall and
//! bindlist keep the bindings; the console's history is kept in q3history.
//! The client state (cl, clc, cls) comes from code/client/client.h,
//! translated by build.zig.
//!
//! The same as the C, which src/client/keys_test.zig compares against
//! (code/client/cl_keys.c with these bugs fixed the same way):
//!  - A binding's commands were split into a 1024 byte stack buffer with
//!    no bound, on press and on release: a ui can bind any length
//!    (UI_KEY_SETBINDING), and a pure server can hand the client its ui.
//!    A command past 1023 characters is cut there now.
//!  - bind joined its arguments into 1024 bytes with strcat: it's cut now.
//!  - CL_KeyEvent took the key number as an index unchecked; a key outside
//!    the table is ignored now.  A one byte key name past 127 read as a
//!    negative key (bind with it read keys[-n]): it's the byte now.
//!  - q3history was believed: its cursor and scroll went into the console
//!    line unchecked (typing then wrote outside it), a line could be four
//!    times the field, a 1024 byte file had no end, and a shorter one (or
//!    an unended quote) went on into what the last save left in the
//!    buffer.  A line that doesn't fit is the end of the history, the
//!    cursor and scroll are kept inside the line, and the file (1023 bytes
//!    at most, as saved) is read into a buffer with room for its end.
//!  - Ctrl-e left the scroll negative on a short line, and the field drew
//!    from before its buffer; a width under one character (the console's
//!    input line at 320x240) gave memcpy a negative length.  The scroll
//!    stops at 0, and a field narrower than a character draws nothing.
//!  - A paste holding ctrl-v pasted again, without end; a pasted control
//!    character edits the field no more.
//!  - A paste into the ui (ctrl-v) never freed the clipboard's copy.
//!  - A character past 255 went into a field as its low byte: a 0 cut the
//!    line before the cursor, and the next edit moved a negative length.
//!    It's ignored now (the platform sends ascii only).
//!  - Enter on a full console line, out of a game, put a slash before it
//!    (losing its last character) and the cursor past its end, into the
//!    history: recalled, overstrike typed past the field.  The cursor stays
//!    on the line now.
//!
//! Known and not fixed (the same in both): key numbers from 256 up print
//! as 0x followed by letters past f; a binding's bytes are signed chars,
//! so bytes past 127 at the start of a command count as blanks; and
//! CL_SaveConsoleHistory with no line entered yet would take line -1 and
//! go round for ever (it's called only after Enter adds one).
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const c = @import("client_c");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn atoi(s: [*c]const u8) c_int;
extern fn strlen(s: [*c]const u8) usize;

const qtrue = c.qtrue;
const qfalse = c.qfalse;
const SMALLCHAR_WIDTH = c.SMALLCHAR_WIDTH;
const COMMAND_HISTORY = c.COMMAND_HISTORY;
const MAX_EDIT_LINE = c.MAX_EDIT_LINE;
const MAX_KEYS = c.MAX_KEYS;

// align(16) here and on the others C sees: on x86-64 it takes an array of
// 16 bytes or more to be, and its optimized loops fault on one that isn't.
pub export var historyEditLines: [COMMAND_HISTORY]c.field_t align(16) = std.mem.zeroes([COMMAND_HISTORY]c.field_t);
/// the number the next line entered gets (not masked)
pub export var nextHistoryLine: c_int = 0;
/// the line shown from the history, nextHistoryLine at most
pub export var historyLine: c_int = 0;
pub export var g_consoleField: c.field_t = std.mem.zeroes(c.field_t);
pub export var chatField: c.field_t = std.mem.zeroes(c.field_t);
pub export var chat_team: c.qboolean = qfalse;
pub export var chat_playerNum: c_int = 0;
pub export var key_overstrikeMode: c.qboolean = qfalse;
pub export var anykeydown: c_int = 0;
pub export var keys: [MAX_KEYS]c.qkey_t align(16) = std.mem.zeroes([MAX_KEYS]c.qkey_t);

const KeyName = struct { name: [*:0]const u8, keynum: c_int };

/// names not here are a lowercase ascii character or 0xnn
const keynames = [_]KeyName{
    .{ .name = "TAB", .keynum = c.K_TAB },
    .{ .name = "ENTER", .keynum = c.K_ENTER },
    .{ .name = "ESCAPE", .keynum = c.K_ESCAPE },
    .{ .name = "SPACE", .keynum = c.K_SPACE },
    .{ .name = "BACKSPACE", .keynum = c.K_BACKSPACE },
    .{ .name = "UPARROW", .keynum = c.K_UPARROW },
    .{ .name = "DOWNARROW", .keynum = c.K_DOWNARROW },
    .{ .name = "LEFTARROW", .keynum = c.K_LEFTARROW },
    .{ .name = "RIGHTARROW", .keynum = c.K_RIGHTARROW },
    .{ .name = "ALT", .keynum = c.K_ALT },
    .{ .name = "CTRL", .keynum = c.K_CTRL },
    .{ .name = "SHIFT", .keynum = c.K_SHIFT },
    .{ .name = "COMMAND", .keynum = c.K_COMMAND },
    .{ .name = "CAPSLOCK", .keynum = c.K_CAPSLOCK },
    .{ .name = "F1", .keynum = c.K_F1 },
    .{ .name = "F2", .keynum = c.K_F2 },
    .{ .name = "F3", .keynum = c.K_F3 },
    .{ .name = "F4", .keynum = c.K_F4 },
    .{ .name = "F5", .keynum = c.K_F5 },
    .{ .name = "F6", .keynum = c.K_F6 },
    .{ .name = "F7", .keynum = c.K_F7 },
    .{ .name = "F8", .keynum = c.K_F8 },
    .{ .name = "F9", .keynum = c.K_F9 },
    .{ .name = "F10", .keynum = c.K_F10 },
    .{ .name = "F11", .keynum = c.K_F11 },
    .{ .name = "F12", .keynum = c.K_F12 },
    .{ .name = "F13", .keynum = c.K_F13 },
    .{ .name = "F14", .keynum = c.K_F14 },
    .{ .name = "F15", .keynum = c.K_F15 },
    .{ .name = "INS", .keynum = c.K_INS },
    .{ .name = "DEL", .keynum = c.K_DEL },
    .{ .name = "PGDN", .keynum = c.K_PGDN },
    .{ .name = "PGUP", .keynum = c.K_PGUP },
    .{ .name = "HOME", .keynum = c.K_HOME },
    .{ .name = "END", .keynum = c.K_END },
    .{ .name = "MOUSE1", .keynum = c.K_MOUSE1 },
    .{ .name = "MOUSE2", .keynum = c.K_MOUSE2 },
    .{ .name = "MOUSE3", .keynum = c.K_MOUSE3 },
    .{ .name = "MOUSE4", .keynum = c.K_MOUSE4 },
    .{ .name = "MOUSE5", .keynum = c.K_MOUSE5 },
    .{ .name = "MWHEELUP", .keynum = c.K_MWHEELUP },
    .{ .name = "MWHEELDOWN", .keynum = c.K_MWHEELDOWN },
    .{ .name = "MWHEELLEFT", .keynum = c.K_MWHEELLEFT },
    .{ .name = "MWHEELRIGHT", .keynum = c.K_MWHEELRIGHT },
    .{ .name = "JOY1", .keynum = c.K_JOY1 },
    .{ .name = "JOY2", .keynum = c.K_JOY2 },
    .{ .name = "JOY3", .keynum = c.K_JOY3 },
    .{ .name = "JOY4", .keynum = c.K_JOY4 },
    .{ .name = "JOY5", .keynum = c.K_JOY5 },
    .{ .name = "JOY6", .keynum = c.K_JOY6 },
    .{ .name = "JOY7", .keynum = c.K_JOY7 },
    .{ .name = "JOY8", .keynum = c.K_JOY8 },
    .{ .name = "JOY9", .keynum = c.K_JOY9 },
    .{ .name = "JOY10", .keynum = c.K_JOY10 },
    .{ .name = "JOY11", .keynum = c.K_JOY11 },
    .{ .name = "JOY12", .keynum = c.K_JOY12 },
    .{ .name = "JOY13", .keynum = c.K_JOY13 },
    .{ .name = "JOY14", .keynum = c.K_JOY14 },
    .{ .name = "JOY15", .keynum = c.K_JOY15 },
    .{ .name = "JOY16", .keynum = c.K_JOY16 },
    .{ .name = "JOY17", .keynum = c.K_JOY17 },
    .{ .name = "JOY18", .keynum = c.K_JOY18 },
    .{ .name = "JOY19", .keynum = c.K_JOY19 },
    .{ .name = "JOY20", .keynum = c.K_JOY20 },
    .{ .name = "JOY21", .keynum = c.K_JOY21 },
    .{ .name = "JOY22", .keynum = c.K_JOY22 },
    .{ .name = "JOY23", .keynum = c.K_JOY23 },
    .{ .name = "JOY24", .keynum = c.K_JOY24 },
    .{ .name = "JOY25", .keynum = c.K_JOY25 },
    .{ .name = "JOY26", .keynum = c.K_JOY26 },
    .{ .name = "JOY27", .keynum = c.K_JOY27 },
    .{ .name = "JOY28", .keynum = c.K_JOY28 },
    .{ .name = "JOY29", .keynum = c.K_JOY29 },
    .{ .name = "JOY30", .keynum = c.K_JOY30 },
    .{ .name = "JOY31", .keynum = c.K_JOY31 },
    .{ .name = "JOY32", .keynum = c.K_JOY32 },
    .{ .name = "AUX1", .keynum = c.K_AUX1 },
    .{ .name = "AUX2", .keynum = c.K_AUX2 },
    .{ .name = "AUX3", .keynum = c.K_AUX3 },
    .{ .name = "AUX4", .keynum = c.K_AUX4 },
    .{ .name = "AUX5", .keynum = c.K_AUX5 },
    .{ .name = "AUX6", .keynum = c.K_AUX6 },
    .{ .name = "AUX7", .keynum = c.K_AUX7 },
    .{ .name = "AUX8", .keynum = c.K_AUX8 },
    .{ .name = "AUX9", .keynum = c.K_AUX9 },
    .{ .name = "AUX10", .keynum = c.K_AUX10 },
    .{ .name = "AUX11", .keynum = c.K_AUX11 },
    .{ .name = "AUX12", .keynum = c.K_AUX12 },
    .{ .name = "AUX13", .keynum = c.K_AUX13 },
    .{ .name = "AUX14", .keynum = c.K_AUX14 },
    .{ .name = "AUX15", .keynum = c.K_AUX15 },
    .{ .name = "AUX16", .keynum = c.K_AUX16 },
    .{ .name = "KP_HOME", .keynum = c.K_KP_HOME },
    .{ .name = "KP_UPARROW", .keynum = c.K_KP_UPARROW },
    .{ .name = "KP_PGUP", .keynum = c.K_KP_PGUP },
    .{ .name = "KP_LEFTARROW", .keynum = c.K_KP_LEFTARROW },
    .{ .name = "KP_5", .keynum = c.K_KP_5 },
    .{ .name = "KP_RIGHTARROW", .keynum = c.K_KP_RIGHTARROW },
    .{ .name = "KP_END", .keynum = c.K_KP_END },
    .{ .name = "KP_DOWNARROW", .keynum = c.K_KP_DOWNARROW },
    .{ .name = "KP_PGDN", .keynum = c.K_KP_PGDN },
    .{ .name = "KP_ENTER", .keynum = c.K_KP_ENTER },
    .{ .name = "KP_INS", .keynum = c.K_KP_INS },
    .{ .name = "KP_DEL", .keynum = c.K_KP_DEL },
    .{ .name = "KP_SLASH", .keynum = c.K_KP_SLASH },
    .{ .name = "KP_MINUS", .keynum = c.K_KP_MINUS },
    .{ .name = "KP_PLUS", .keynum = c.K_KP_PLUS },
    .{ .name = "KP_NUMLOCK", .keynum = c.K_KP_NUMLOCK },
    .{ .name = "KP_STAR", .keynum = c.K_KP_STAR },
    .{ .name = "KP_EQUALS", .keynum = c.K_KP_EQUALS },
    .{ .name = "PAUSE", .keynum = c.K_PAUSE },
    .{ .name = "SEMICOLON", .keynum = ';' },
    .{ .name = "WORLD_0", .keynum = c.K_WORLD_0 },
    .{ .name = "WORLD_1", .keynum = c.K_WORLD_1 },
    .{ .name = "WORLD_2", .keynum = c.K_WORLD_2 },
    .{ .name = "WORLD_3", .keynum = c.K_WORLD_3 },
    .{ .name = "WORLD_4", .keynum = c.K_WORLD_4 },
    .{ .name = "WORLD_5", .keynum = c.K_WORLD_5 },
    .{ .name = "WORLD_6", .keynum = c.K_WORLD_6 },
    .{ .name = "WORLD_7", .keynum = c.K_WORLD_7 },
    .{ .name = "WORLD_8", .keynum = c.K_WORLD_8 },
    .{ .name = "WORLD_9", .keynum = c.K_WORLD_9 },
    .{ .name = "WORLD_10", .keynum = c.K_WORLD_10 },
    .{ .name = "WORLD_11", .keynum = c.K_WORLD_11 },
    .{ .name = "WORLD_12", .keynum = c.K_WORLD_12 },
    .{ .name = "WORLD_13", .keynum = c.K_WORLD_13 },
    .{ .name = "WORLD_14", .keynum = c.K_WORLD_14 },
    .{ .name = "WORLD_15", .keynum = c.K_WORLD_15 },
    .{ .name = "WORLD_16", .keynum = c.K_WORLD_16 },
    .{ .name = "WORLD_17", .keynum = c.K_WORLD_17 },
    .{ .name = "WORLD_18", .keynum = c.K_WORLD_18 },
    .{ .name = "WORLD_19", .keynum = c.K_WORLD_19 },
    .{ .name = "WORLD_20", .keynum = c.K_WORLD_20 },
    .{ .name = "WORLD_21", .keynum = c.K_WORLD_21 },
    .{ .name = "WORLD_22", .keynum = c.K_WORLD_22 },
    .{ .name = "WORLD_23", .keynum = c.K_WORLD_23 },
    .{ .name = "WORLD_24", .keynum = c.K_WORLD_24 },
    .{ .name = "WORLD_25", .keynum = c.K_WORLD_25 },
    .{ .name = "WORLD_26", .keynum = c.K_WORLD_26 },
    .{ .name = "WORLD_27", .keynum = c.K_WORLD_27 },
    .{ .name = "WORLD_28", .keynum = c.K_WORLD_28 },
    .{ .name = "WORLD_29", .keynum = c.K_WORLD_29 },
    .{ .name = "WORLD_30", .keynum = c.K_WORLD_30 },
    .{ .name = "WORLD_31", .keynum = c.K_WORLD_31 },
    .{ .name = "WORLD_32", .keynum = c.K_WORLD_32 },
    .{ .name = "WORLD_33", .keynum = c.K_WORLD_33 },
    .{ .name = "WORLD_34", .keynum = c.K_WORLD_34 },
    .{ .name = "WORLD_35", .keynum = c.K_WORLD_35 },
    .{ .name = "WORLD_36", .keynum = c.K_WORLD_36 },
    .{ .name = "WORLD_37", .keynum = c.K_WORLD_37 },
    .{ .name = "WORLD_38", .keynum = c.K_WORLD_38 },
    .{ .name = "WORLD_39", .keynum = c.K_WORLD_39 },
    .{ .name = "WORLD_40", .keynum = c.K_WORLD_40 },
    .{ .name = "WORLD_41", .keynum = c.K_WORLD_41 },
    .{ .name = "WORLD_42", .keynum = c.K_WORLD_42 },
    .{ .name = "WORLD_43", .keynum = c.K_WORLD_43 },
    .{ .name = "WORLD_44", .keynum = c.K_WORLD_44 },
    .{ .name = "WORLD_45", .keynum = c.K_WORLD_45 },
    .{ .name = "WORLD_46", .keynum = c.K_WORLD_46 },
    .{ .name = "WORLD_47", .keynum = c.K_WORLD_47 },
    .{ .name = "WORLD_48", .keynum = c.K_WORLD_48 },
    .{ .name = "WORLD_49", .keynum = c.K_WORLD_49 },
    .{ .name = "WORLD_50", .keynum = c.K_WORLD_50 },
    .{ .name = "WORLD_51", .keynum = c.K_WORLD_51 },
    .{ .name = "WORLD_52", .keynum = c.K_WORLD_52 },
    .{ .name = "WORLD_53", .keynum = c.K_WORLD_53 },
    .{ .name = "WORLD_54", .keynum = c.K_WORLD_54 },
    .{ .name = "WORLD_55", .keynum = c.K_WORLD_55 },
    .{ .name = "WORLD_56", .keynum = c.K_WORLD_56 },
    .{ .name = "WORLD_57", .keynum = c.K_WORLD_57 },
    .{ .name = "WORLD_58", .keynum = c.K_WORLD_58 },
    .{ .name = "WORLD_59", .keynum = c.K_WORLD_59 },
    .{ .name = "WORLD_60", .keynum = c.K_WORLD_60 },
    .{ .name = "WORLD_61", .keynum = c.K_WORLD_61 },
    .{ .name = "WORLD_62", .keynum = c.K_WORLD_62 },
    .{ .name = "WORLD_63", .keynum = c.K_WORLD_63 },
    .{ .name = "WORLD_64", .keynum = c.K_WORLD_64 },
    .{ .name = "WORLD_65", .keynum = c.K_WORLD_65 },
    .{ .name = "WORLD_66", .keynum = c.K_WORLD_66 },
    .{ .name = "WORLD_67", .keynum = c.K_WORLD_67 },
    .{ .name = "WORLD_68", .keynum = c.K_WORLD_68 },
    .{ .name = "WORLD_69", .keynum = c.K_WORLD_69 },
    .{ .name = "WORLD_70", .keynum = c.K_WORLD_70 },
    .{ .name = "WORLD_71", .keynum = c.K_WORLD_71 },
    .{ .name = "WORLD_72", .keynum = c.K_WORLD_72 },
    .{ .name = "WORLD_73", .keynum = c.K_WORLD_73 },
    .{ .name = "WORLD_74", .keynum = c.K_WORLD_74 },
    .{ .name = "WORLD_75", .keynum = c.K_WORLD_75 },
    .{ .name = "WORLD_76", .keynum = c.K_WORLD_76 },
    .{ .name = "WORLD_77", .keynum = c.K_WORLD_77 },
    .{ .name = "WORLD_78", .keynum = c.K_WORLD_78 },
    .{ .name = "WORLD_79", .keynum = c.K_WORLD_79 },
    .{ .name = "WORLD_80", .keynum = c.K_WORLD_80 },
    .{ .name = "WORLD_81", .keynum = c.K_WORLD_81 },
    .{ .name = "WORLD_82", .keynum = c.K_WORLD_82 },
    .{ .name = "WORLD_83", .keynum = c.K_WORLD_83 },
    .{ .name = "WORLD_84", .keynum = c.K_WORLD_84 },
    .{ .name = "WORLD_85", .keynum = c.K_WORLD_85 },
    .{ .name = "WORLD_86", .keynum = c.K_WORLD_86 },
    .{ .name = "WORLD_87", .keynum = c.K_WORLD_87 },
    .{ .name = "WORLD_88", .keynum = c.K_WORLD_88 },
    .{ .name = "WORLD_89", .keynum = c.K_WORLD_89 },
    .{ .name = "WORLD_90", .keynum = c.K_WORLD_90 },
    .{ .name = "WORLD_91", .keynum = c.K_WORLD_91 },
    .{ .name = "WORLD_92", .keynum = c.K_WORLD_92 },
    .{ .name = "WORLD_93", .keynum = c.K_WORLD_93 },
    .{ .name = "WORLD_94", .keynum = c.K_WORLD_94 },
    .{ .name = "WORLD_95", .keynum = c.K_WORLD_95 },
    .{ .name = "WINDOWS", .keynum = c.K_SUPER },
    .{ .name = "COMPOSE", .keynum = c.K_COMPOSE },
    .{ .name = "MODE", .keynum = c.K_MODE },
    .{ .name = "HELP", .keynum = c.K_HELP },
    .{ .name = "PRINT", .keynum = c.K_PRINT },
    .{ .name = "SYSREQ", .keynum = c.K_SYSREQ },
    .{ .name = "SCROLLOCK", .keynum = c.K_SCROLLOCK },
    .{ .name = "BREAK", .keynum = c.K_BREAK },
    .{ .name = "MENU", .keynum = c.K_MENU },
    .{ .name = "POWER", .keynum = c.K_POWER },
    .{ .name = "EURO", .keynum = c.K_EURO },
    .{ .name = "UNDO", .keynum = c.K_UNDO },
};

/// A C char's value: signed, as the C reads it
fn sc(b: u8) c_int {
    return @as(i8, @bitCast(b));
}

fn len0(s: [*c]const u8) c_int {
    return cast(c_int, strlen(s));
}

/// tolower on a key number
fn lower(key: c_int) c_int {
    return if ('A' <= key and key <= 'Z') key + ('a' - 'A') else key;
}

fn down(k: c_int) bool {
    return keys[cast(usize, k)].down != 0;
}

// ---- edit fields ------------------------------------------------------------

/// Field_VariableSizeDraw: the field, scrolled to keep the cursor in sight,
/// and its blinking cursor (x, y and width in pixels)
fn variableSizeDraw(edit: *c.field_t, x: c_int, y: c_int, width: c_int, size: c_int, showCursor: c.qboolean) void {
    var drawLen = edit.widthInChars;
    const len = len0(&edit.buffer) + 1;
    // only inside the width given
    if (width < drawLen *% SMALLCHAR_WIDTH) drawLen = @divTrunc(width, SMALLCHAR_WIDTH);
    if (drawLen < 0) drawLen = 0; // (see the header)

    // the cursor in sight
    var prestep: c_int = undefined;
    if (len <= drawLen) {
        prestep = 0;
    } else {
        if (len < edit.scroll +% drawLen) {
            edit.scroll = len - drawLen;
            if (edit.scroll < 0) edit.scroll = 0;
        }
        prestep = edit.scroll;
    }
    if (len < prestep +% drawLen) drawLen = len -% prestep;
    if (c.MAX_STRING_CHARS <= drawLen) Com_Error(c.ERR_DROP, "drawLen >= MAX_STRING_CHARS");

    var str: [c.MAX_STRING_CHARS]u8 = undefined;
    const n: usize = cast(usize, drawLen);
    const from: [*]const u8 = @ptrCast(&edit.buffer);
    @memcpy(str[0..n], (from + cast(usize, prestep))[0..n]);
    str[n] = 0;

    if (size == SMALLCHAR_WIDTH) {
        var color = [4]f32{ 1.0, 1.0, 1.0, 1.0 };
        c.SCR_DrawSmallStringExt(x, y, &str, &color, qfalse);
    } else {
        // big, with a drop shadow
        c.SCR_DrawBigString(x, y, &str, 1.0);
    }

    if (showCursor == 0) return;
    if ((c.cls.realtime >> 8) & 1 != 0) return; // off blink
    const cursorChar: c_int = if (key_overstrikeMode != 0) 11 else 10;
    const i = drawLen - c.Q_PrintStrlen(&str) - 1;
    const cx = x +% (edit.cursor -% prestep -% i) *% size;
    if (size == SMALLCHAR_WIDTH) {
        c.SCR_DrawSmallChar(cx, y, cursorChar);
    } else {
        str[0] = cast(u8, cursorChar);
        str[1] = 0;
        c.SCR_DrawBigString(cx, y, &str, 1.0);
    }
}

pub export fn Field_Draw(edit: *c.field_t, x: c_int, y: c_int, width: c_int, showCursor: c.qboolean) void {
    variableSizeDraw(edit, x, y, width, SMALLCHAR_WIDTH, showCursor);
}

pub export fn Field_BigDraw(edit: *c.field_t, x: c_int, y: c_int, width: c_int, showCursor: c.qboolean) void {
    variableSizeDraw(edit, x, y, width, c.BIGCHAR_WIDTH, showCursor);
}

/// Field_Paste: the clipboard, as if typed (insert or overstrike); its
/// control characters left out (see the header)
fn paste(edit: *c.field_t) void {
    const cbd: [*c]u8 = c.Sys_GetClipboardData() orelse return;
    const n = strlen(cbd);
    for (cbd[0..n]) |b| {
        if (sc(b) < ' ') continue;
        Field_CharEvent(edit, sc(b));
    }
    c.Z_Free(cbd);
}

/// Field_KeyDownEvent: the line editing keys of the console, the chat
/// line and the menus' fields (the printable ones come as char events)
pub export fn Field_KeyDownEvent(edit: *c.field_t, key_in: c_int) void {
    // shift-insert is paste
    if ((key_in == c.K_INS or key_in == c.K_KP_INS) and down(c.K_SHIFT)) {
        paste(edit);
        return;
    }
    const key = lower(key_in);
    const len = len0(&edit.buffer);
    switch (key) {
        c.K_DEL => if (edit.cursor < len) {
            const at: usize = cast(usize, edit.cursor);
            const b: [*]u8 = @ptrCast(&edit.buffer);
            std.mem.copyForwards(u8, b[at..][0..cast(usize, len - edit.cursor)], b[at + 1 ..][0..cast(usize, len - edit.cursor)]);
        },
        c.K_RIGHTARROW => if (edit.cursor < len) {
            edit.cursor += 1;
        },
        c.K_LEFTARROW => if (0 < edit.cursor) {
            edit.cursor -= 1;
        },
        c.K_HOME => edit.cursor = 0,
        c.K_END => edit.cursor = len,
        c.K_INS => key_overstrikeMode = @intFromBool(key_overstrikeMode == 0),
        else => {},
    }
    // the cursor back in sight
    if (edit.cursor < edit.scroll) {
        edit.scroll = edit.cursor;
    } else if (edit.scroll +% edit.widthInChars <= edit.cursor and edit.cursor <= len) {
        edit.scroll = edit.cursor -% edit.widthInChars +% 1;
    }
}

const ctrl_a = 'a' - 'a' + 1;
const ctrl_c = 'c' - 'a' + 1;
const ctrl_e = 'e' - 'a' + 1;
const ctrl_h = 'h' - 'a' + 1;
const ctrl_v = 'v' - 'a' + 1;

/// Field_CharEvent
pub export fn Field_CharEvent(edit: *c.field_t, ch: c_int) void {
    if (ch == ctrl_v) {
        paste(edit);
        return;
    }
    if (ch == ctrl_c) {
        c.Field_Clear(edit);
        return;
    }
    const len = len0(&edit.buffer);
    const b: [*]u8 = @ptrCast(&edit.buffer);
    if (ch == ctrl_h) { // backspace
        if (0 < edit.cursor) {
            const at: usize = cast(usize, edit.cursor);
            std.mem.copyForwards(u8, b[at - 1 ..][0..cast(usize, len + 1 - edit.cursor)], b[at..][0..cast(usize, len + 1 - edit.cursor)]);
            edit.cursor -= 1;
            if (edit.cursor < edit.scroll) edit.scroll -%= 1;
        }
        return;
    }
    if (ch == ctrl_a) { // home
        edit.cursor = 0;
        edit.scroll = 0;
        return;
    }
    if (ch == ctrl_e) { // end
        edit.cursor = len;
        edit.scroll = edit.cursor -% edit.widthInChars;
        if (edit.scroll < 0) edit.scroll = 0; // (see the header)
        return;
    }
    // the other non printable characters
    if (ch < 32) return;
    // not a byte (see the header)
    if (255 < ch) return;

    if (key_overstrikeMode != 0) {
        if (edit.cursor == MAX_EDIT_LINE - 1) return;
        b[cast(usize, edit.cursor)] = @truncate(@as(c_uint, @bitCast(ch)));
        edit.cursor += 1;
    } else { // insert
        if (len == MAX_EDIT_LINE - 1) return; // full
        const at: usize = cast(usize, edit.cursor);
        const n: usize = cast(usize, len + 1 - edit.cursor);
        std.mem.copyBackwards(u8, b[at + 1 ..][0..n], b[at..][0..n]);
        b[at] = @truncate(@as(c_uint, @bitCast(ch)));
        edit.cursor += 1;
    }
    if (edit.widthInChars <= edit.cursor) edit.scroll +%= 1;
    if (edit.cursor == len + 1) b[cast(usize, edit.cursor)] = 0;
}

// ---- the console line ---------------------------------------------------

/// Console_Key: the console's keys: enter, completion, history, scrolling
fn consoleKey(key: c_int) void {
    // ctrl-l clears the screen
    if (key == 'l' and down(c.K_CTRL)) {
        c.Cbuf_AddText("clear\n");
        return;
    }
    const f = &g_consoleField;
    if (key == c.K_ENTER or key == c.K_KP_ENTER) {
        // not in the game: a slash first, if it hasn't one
        if (c.cls.state != c.CA_ACTIVE and f.buffer[0] != '\\' and f.buffer[0] != '/') {
            var temp: [MAX_EDIT_LINE - 1]u8 = undefined;
            c.Q_strncpyz(&temp, &f.buffer, temp.len);
            c.Com_sprintf(&f.buffer, f.buffer.len, "\\%s", &temp);
            f.cursor += 1;
            // (see the header)
            if (len0(&f.buffer) < f.cursor) f.cursor = len0(&f.buffer);
        }
        c.Com_Printf("]%s\n", &f.buffer);
        if (f.buffer[0] == '\\' or f.buffer[0] == '/') {
            // a slash: a command
            const b: [*]u8 = @ptrCast(&f.buffer);
            c.Cbuf_AddText(b + 1);
            c.Cbuf_AddText("\n");
        } else {
            // the rest is chat; an empty line only scrolls, and isn't kept
            if (f.buffer[0] == 0) return;
            c.Cbuf_AddText("cmd say ");
            c.Cbuf_AddText(&f.buffer);
            c.Cbuf_AddText("\n");
        }
        // into the history
        historyEditLines[cast(usize, @rem(nextHistoryLine, COMMAND_HISTORY))] = f.*;
        nextHistoryLine += 1;
        historyLine = nextHistoryLine;
        c.Field_Clear(f);
        f.widthInChars = c.g_console_field_width;
        CL_SaveConsoleHistory();
        // the command may take a while
        if (c.cls.state == c.CA_DISCONNECTED) c.SCR_UpdateScreen();
        return;
    }

    if (key == c.K_TAB) {
        c.Field_AutoComplete(f);
        return;
    }

    // the history (ctrl-p and ctrl-n as on unix)
    if ((key == c.K_MWHEELUP and down(c.K_SHIFT)) or key == c.K_UPARROW or (key == c.K_KP_UPARROW and !down(c.K_KP_NUMLOCK)) or
        (lower(key) == 'p' and down(c.K_CTRL)))
    {
        if (nextHistoryLine - historyLine < COMMAND_HISTORY and 0 < historyLine) historyLine -= 1;
        f.* = historyEditLines[cast(usize, @rem(historyLine, COMMAND_HISTORY))];
        return;
    }
    if ((key == c.K_MWHEELDOWN and down(c.K_SHIFT)) or key == c.K_DOWNARROW or (key == c.K_KP_DOWNARROW and !down(c.K_KP_NUMLOCK)) or
        (lower(key) == 'n' and down(c.K_CTRL)))
    {
        historyLine += 1;
        if (nextHistoryLine <= historyLine) {
            historyLine = nextHistoryLine;
            c.Field_Clear(f);
            f.widthInChars = c.g_console_field_width;
            return;
        }
        f.* = historyEditLines[cast(usize, @rem(historyLine, COMMAND_HISTORY))];
        return;
    }

    // scrolling (ctrl with the wheel: faster)
    if (key == c.K_PGUP) {
        c.Con_PageUp();
        return;
    }
    if (key == c.K_PGDN) {
        c.Con_PageDown();
        return;
    }
    if (key == c.K_MWHEELUP) {
        c.Con_PageUp();
        if (down(c.K_CTRL)) {
            c.Con_PageUp();
            c.Con_PageUp();
        }
        return;
    }
    if (key == c.K_MWHEELDOWN) {
        c.Con_PageDown();
        if (down(c.K_CTRL)) {
            c.Con_PageDown();
            c.Con_PageDown();
        }
        return;
    }
    if (key == c.K_HOME and down(c.K_CTRL)) {
        c.Con_Top();
        return;
    }
    if (key == c.K_END and down(c.K_CTRL)) {
        c.Con_Bottom();
        return;
    }
    Field_KeyDownEvent(f, key);
}

/// Message_Key: the chat line
fn messageKey(key: c_int) void {
    if (key == c.K_ESCAPE) {
        c.cls.keyCatchers &= ~@as(c_int, c.KEYCATCH_MESSAGE);
        c.Field_Clear(&chatField);
        return;
    }
    if (key == c.K_ENTER or key == c.K_KP_ENTER) {
        if (chatField.buffer[0] != 0 and c.cls.state == c.CA_ACTIVE) {
            var buffer: [c.MAX_STRING_CHARS]u8 = undefined;
            if (chat_playerNum != -1) {
                c.Com_sprintf(&buffer, buffer.len, "tell %i \"%s\"\n", chat_playerNum, &chatField.buffer);
            } else if (chat_team != 0) {
                c.Com_sprintf(&buffer, buffer.len, "say_team \"%s\"\n", &chatField.buffer);
            } else {
                c.Com_sprintf(&buffer, buffer.len, "say \"%s\"\n", &chatField.buffer);
            }
            c.CL_AddReliableCommand(&buffer);
        }
        c.cls.keyCatchers &= ~@as(c_int, c.KEYCATCH_MESSAGE);
        c.Field_Clear(&chatField);
        return;
    }
    Field_KeyDownEvent(&chatField, key);
}

// ---- the keys and their bindings ----------------------------------------

pub export fn Key_GetOverstrikeMode() c.qboolean {
    return key_overstrikeMode;
}

pub export fn Key_SetOverstrikeMode(state: c.qboolean) void {
    key_overstrikeMode = state;
}

pub export fn Key_IsDown(keynum: c_int) c.qboolean {
    if (keynum < 0 or MAX_KEYS <= keynum) return qfalse;
    return keys[cast(usize, keynum)].down;
}

fn hexDigit(ch: c_int) c_int {
    if ('0' <= ch and ch <= '9') return ch - '0';
    if ('a' <= ch and ch <= 'f') return ch - 'a' + 10;
    return 0;
}

/// Key_StringToKeynum: a one character name is its character, 0xnn its
/// hex (for keys with no name), the rest from the names; -1 for none
pub export fn Key_StringToKeynum(str: [*c]const u8) c_int {
    if (str == null or str[0] == 0) return -1;
    if (str[1] == 0) return str[0]; // (the byte: see the header)
    if (str[0] == '0' and str[1] == 'x' and strlen(str) == 4)
        return hexDigit(sc(str[2])) * 16 + hexDigit(sc(str[3]));
    for (keynames) |k| {
        if (c.Q_stricmp(str, k.name) == 0) return k.keynum;
    }
    return -1;
}

var tinystr: [5]u8 = undefined;

fn hexChar(n: c_int) u8 {
    return cast(u8, if (9 < n) n - 10 + 'a' else n + '0');
}

/// Key_KeynumToString: a printable ascii character, a name or 0xnn
pub export fn Key_KeynumToString(keynum: c_int) [*c]u8 {
    if (keynum == -1) return @constCast("<KEY NOT FOUND>");
    if (keynum < 0 or MAX_KEYS <= keynum) return @constCast("<OUT OF RANGE>");
    // printable ascii (not the quote)
    if (32 < keynum and keynum < 127 and keynum != '"' and keynum != ';') {
        tinystr[0] = cast(u8, keynum);
        tinystr[1] = 0;
        return &tinystr;
    }
    for (keynames) |k| {
        if (keynum == k.keynum) return @constCast(k.name);
    }
    tinystr[0] = '0';
    tinystr[1] = 'x';
    tinystr[2] = hexChar(keynum >> 4);
    tinystr[3] = hexChar(keynum & 15);
    tinystr[4] = 0;
    return &tinystr;
}

/// Key_SetBinding: like an archived cvar changing, it has the config
/// written at the next chance
pub export fn Key_SetBinding(keynum: c_int, binding: [*c]const u8) void {
    if (keynum < 0 or MAX_KEYS <= keynum) return;
    const k = &keys[cast(usize, keynum)];
    if (k.binding != null) c.Z_Free(k.binding);
    k.binding = c.CopyString(binding);
    c.cvar_modifiedFlags |= c.CVAR_ARCHIVE;
}

pub export fn Key_GetBinding(keynum: c_int) [*c]u8 {
    if (keynum < 0 or MAX_KEYS <= keynum) return @constCast("");
    return keys[cast(usize, keynum)].binding;
}

/// Key_GetKey: the first key bound to the binding, or -1
pub export fn Key_GetKey(binding: [*c]const u8) c_int {
    if (binding != null) {
        for (&keys, 0..) |*k, i| {
            if (k.binding != null and c.Q_stricmp(binding, k.binding) == 0) return cast(c_int, i);
        }
    }
    return -1;
}

fn unbind() callconv(.c) void {
    if (c.Cmd_Argc() != 2) {
        c.Com_Printf("unbind <key> : remove commands from a key\n");
        return;
    }
    const b = Key_StringToKeynum(c.Cmd_Argv(1));
    if (b == -1) {
        c.Com_Printf("\"%s\" isn't a valid key\n", c.Cmd_Argv(1));
        return;
    }
    Key_SetBinding(b, "");
}

fn unbindall() callconv(.c) void {
    for (&keys, 0..) |*k, i| {
        if (k.binding != null) Key_SetBinding(cast(c_int, i), "");
    }
}

fn bind() callconv(.c) void {
    const argc = c.Cmd_Argc();
    if (argc < 2) {
        c.Com_Printf("bind <key> [command] : attach a command to a key\n");
        return;
    }
    const b = Key_StringToKeynum(c.Cmd_Argv(1));
    if (b == -1) {
        c.Com_Printf("\"%s\" isn't a valid key\n", c.Cmd_Argv(1));
        return;
    }
    if (argc == 2) {
        const kb = keys[cast(usize, b)].binding;
        if (kb != null and kb[0] != 0) {
            c.Com_Printf("\"%s\" = \"%s\"\n", c.Cmd_Argv(1), kb);
        } else {
            c.Com_Printf("\"%s\" is not bound\n", c.Cmd_Argv(1));
        }
        return;
    }
    // the rest of the command line (see the header)
    var cmd: [1024]u8 = undefined;
    cmd[0] = 0;
    var i: c_int = 2;
    while (i < argc) : (i += 1) {
        c.Q_strcat(&cmd, cmd.len, c.Cmd_Argv(i));
        if (i != argc - 1) c.Q_strcat(&cmd, cmd.len, " ");
    }
    Key_SetBinding(b, &cmd);
}

/// Key_WriteBindings: "bind key value" lines
pub export fn Key_WriteBindings(f: c.fileHandle_t) void {
    c.FS_Printf(f, "unbindall\n");
    for (&keys, 0..) |*k, i| {
        if (k.binding != null and k.binding[0] != 0)
            c.FS_Printf(f, "bind %s \"%s\"\n", Key_KeynumToString(cast(c_int, i)), k.binding);
    }
}

fn bindlist() callconv(.c) void {
    for (&keys, 0..) |*k, i| {
        if (k.binding != null and k.binding[0] != 0)
            c.Com_Printf("%s \"%s\"\n", Key_KeynumToString(cast(c_int, i)), k.binding);
    }
}

pub export fn Key_KeynameCompletion(callback: ?*const fn ([*c]const u8) callconv(.c) void) void {
    for (keynames) |k| callback.?(k.name);
}

pub export fn CL_InitKeyCommands() void {
    c.Cmd_AddCommand("bind", &bind);
    c.Cmd_AddCommand("unbind", &unbind);
    c.Cmd_AddCommand("unbindall", &unbindall);
    c.Cmd_AddCommand("bindlist", &bindlist);
}

/// The commands of a binding, split at ';': each +command as given (on
/// release its -command) with the key and time, which tell sources apart
/// and correct within a frame, and the rest (on release, only after a
/// +command).  A command past 1023 characters is cut (see the header).
fn bindingCommands(key: c_int, kb: [*c]const u8, time: c_uint, release: bool) void {
    var button: [1024]u8 = undefined;
    var cmd: [1024]u8 = undefined;
    var n: usize = 0;
    var keyevent = false;
    var i: usize = 0;
    while (true) : (i += 1) {
        if (kb[i] == ';' or kb[i] == 0) {
            button[n] = 0;
            if (button[0] == '+') {
                if (release) {
                    c.Com_sprintf(&cmd, cmd.len, "-%s %i %i\n", button[1..].ptr, key, time);
                } else {
                    c.Com_sprintf(&cmd, cmd.len, "%s %i %i\n", &button, key, time);
                }
                c.Cbuf_AddText(&cmd);
                keyevent = true;
            } else if (!release or keyevent) {
                // a command for the press only
                c.Cbuf_AddText(&button);
                c.Cbuf_AddText("\n");
            }
            n = 0;
            while ((sc(kb[i]) <= ' ' or kb[i] == ';') and kb[i] != 0) i += 1;
        }
        if (n < button.len - 1) {
            button[n] = kb[i];
            n += 1;
        }
        if (kb[i] == 0) break;
    }
}

/// CL_AddKeyUpCommands
fn addKeyUpCommands(key: c_int, kb: [*c]const u8, time: c_uint) void {
    if (kb == null) return;
    bindingCommands(key, kb, time, true);
}

fn catching(what: c_int) bool {
    return c.cls.keyCatchers & what != 0;
}

/// CL_KeyEvent: a key down or up, from the system
pub export fn CL_KeyEvent(key_in: c_int, isDown: c.qboolean, time: c_uint) void {
    var key = key_in;
    if (key < 0 or MAX_KEYS <= key) return; // (see the header)
    const k = &keys[cast(usize, key)];

    // auto-repeat, and BUTTON_ANY
    k.down = isDown;
    if (isDown != 0) {
        k.repeats += 1;
        if (k.repeats == 1) anykeydown += 1;
    } else {
        k.repeats = 0;
        anykeydown -= 1;
        if (anykeydown < 0) anykeydown = 0;
    }

    // alt-enter: full screen (on Windows the system's)
    if (builtin.os.tag != .windows and key == c.K_ENTER and isDown != 0 and down(c.K_ALT)) {
        Key_ClearStates();
        c.Cvar_SetValue("r_fullscreen", cast(f32, @intFromBool(c.Cvar_VariableIntegerValue("r_fullscreen") == 0)));
        return;
    }

    if (c.cl_altTab.*.integer != 0 and key == c.K_TAB and isDown != 0 and down(c.K_ALT)) {
        Key_ClearStates();
        c.Cvar_SetValue("r_minimize", 1);
        return;
    }

    // the console key, which can't be unbound
    if (key == '`' or key == '~' or (key == c.K_ESCAPE and down(c.K_SHIFT))) {
        if (isDown == 0) return;
        c.Con_ToggleConsole_f();
        Key_ClearStates();
        return;
    }

    // a key during a demo or cinematic stops it (bound keys still work)
    if (isDown != 0 and (key < 128 or key == c.K_MOUSE1) and (c.clc.demoplaying != 0 or c.cls.state == c.CA_CINEMATIC) and c.cls.keyCatchers == 0) {
        if (c.Cvar_VariableValue("com_cameraMode") == 0) {
            c.Cvar_Set("nextdemo", "");
            key = c.K_ESCAPE;
        }
    }

    // the download question: whether to trust the server's data
    if (c.clc.dlquerying != 0 and isDown != 0) {
        c.CL_DownloadMenu(key);
        return;
    }

    // escape is always special
    if (key == c.K_ESCAPE and isDown != 0) {
        if (catching(c.KEYCATCH_MESSAGE)) {
            messageKey(key);
            return;
        }
        // out of the cgame's
        if (catching(c.KEYCATCH_CGAME)) {
            c.cls.keyCatchers &= ~@as(c_int, c.KEYCATCH_CGAME);
            _ = c.VM_Call(c.cgvm, c.CG_EVENT_HANDLING, c.CGAME_EVENT_NONE);
            return;
        }
        if (catching(c.KEYCATCH_RADIO)) c.cls.keyCatchers &= ~@as(c_int, c.KEYCATCH_RADIO);
        if (!catching(c.KEYCATCH_UI)) {
            if (c.cls.state == c.CA_ACTIVE and c.clc.demoplaying == 0) {
                _ = c.VM_Call(c.uivm, c.UI_SET_ACTIVE_MENU, c.UIMENU_INGAME);
            } else {
                c.CL_Disconnect_f();
                c.S_StopAllSounds();
                _ = c.VM_Call(c.uivm, c.UI_SET_ACTIVE_MENU, c.UIMENU_MAIN);
            }
            return;
        }
        _ = c.VM_Call(c.uivm, c.UI_KEY_EVENT, key, isDown);
        return;
    }

    // a release only acts for a +command binding, even in the console and
    // menus, so nothing keeps going from before a switch
    if (isDown == 0) {
        addKeyUpCommands(key, k.binding, time);
        if (catching(c.KEYCATCH_UI) and c.uivm != null) {
            _ = c.VM_Call(c.uivm, c.UI_KEY_EVENT, key, isDown);
        } else if (catching(c.KEYCATCH_CGAME) and c.cgvm != null) {
            _ = c.VM_Call(c.cgvm, c.CG_KEY_EVENT, key, isDown);
        }
        return;
    }

    if (catching(c.KEYCATCH_RADIO) and !catching(c.KEYCATCH_CONSOLE)) {
        if ('0' <= key and key <= '9') return;
    }

    // the press to its handler
    if (catching(c.KEYCATCH_CONSOLE)) {
        consoleKey(key);
    } else if (catching(c.KEYCATCH_UI)) {
        if (c.uivm != null) _ = c.VM_Call(c.uivm, c.UI_KEY_EVENT, key, isDown);
    } else if (catching(c.KEYCATCH_CGAME)) {
        if (c.cgvm != null) _ = c.VM_Call(c.cgvm, c.CG_KEY_EVENT, key, isDown);
    } else if (catching(c.KEYCATCH_MESSAGE)) {
        messageKey(key);
    } else if (c.cls.state == c.CA_DISCONNECTED) {
        consoleKey(key);
    } else {
        // the binding
        const kb = keys[cast(usize, key)].binding;
        if (kb == null) {
            if (200 <= key) c.Com_Printf("%s is unbound, use controls menu to set.\n", Key_KeynumToString(key));
        } else if (kb[0] == '+') {
            bindingCommands(key, kb, time, false);
        } else {
            c.Cbuf_AddText(kb);
            c.Cbuf_AddText("\n");
        }
    }
}

/// CL_CharEvent: a typed character (shift and caps lock applied)
pub export fn CL_CharEvent(key: c_int) void {
    // the console key isn't a character, nor is delete
    if (key == '`' or key == '~') return;
    if (key == 127) return;
    if (catching(c.KEYCATCH_CONSOLE)) {
        Field_CharEvent(&g_consoleField, key);
    } else if (catching(c.KEYCATCH_UI)) {
        if (key == ctrl_v) {
            // a paste: the clipboard as typed (with no clipboard, no
            // call: the ui would crash)
            const cbd: [*c]u8 = c.Sys_GetClipboardData() orelse return;
            const n = strlen(cbd);
            var i: usize = 0;
            while (i < n and i < c.MAX_STRING_CHARS) : (i += 1) {
                if (c.Q_isprint(sc(cbd[i])) != 0) _ = c.VM_Call(c.uivm, c.UI_KEY_EVENT, sc(cbd[i]) | c.K_CHAR_FLAG, qtrue);
            }
            c.Z_Free(cbd); // (see the header)
        } else {
            _ = c.VM_Call(c.uivm, c.UI_KEY_EVENT, key | c.K_CHAR_FLAG, qtrue);
        }
    } else if (catching(c.KEYCATCH_MESSAGE)) {
        Field_CharEvent(&chatField, key);
    } else if (c.cls.state == c.CA_DISCONNECTED) {
        Field_CharEvent(&g_consoleField, key);
    }
}

/// Key_ClearStates: every key up
pub export fn Key_ClearStates() void {
    anykeydown = 0;
    for (&keys, 0..) |*k, i| {
        if (k.down != 0) CL_KeyEvent(cast(c_int, i), qfalse, 0);
        k.down = qfalse;
        k.repeats = 0;
    }
}

// ---- q3history ------------------------------------------------------------

/// MAX_CMD_LINE at most
const MAX_CONSOLE_SAVE_BUFFER = 1024;
const CONSOLE_HISTORY_FILE = "q3history";
/// (and a byte past the end of a full one, see CL_LoadConsoleHistory)
pub var consoleSaveBuffer: [MAX_CONSOLE_SAVE_BUFFER + 1]u8 = std.mem.zeroes([MAX_CONSOLE_SAVE_BUFFER + 1]u8);
pub var consoleSaveBufferSize: c_int = 0;

/// CL_LoadConsoleHistory: lines of "cursor scroll length text", newest first
pub export fn CL_LoadConsoleHistory() void {
    var f: c.fileHandle_t = 0;
    consoleSaveBufferSize = c.FS_FOpenFileRead(CONSOLE_HISTORY_FILE, &f, qfalse);
    if (f == 0) {
        c.Com_Printf("Couldn't read %s.\n", CONSOLE_HISTORY_FILE);
        return;
    }
    // room for the end, and a byte past it for an unended quote, which
    // COM_Parse steps over (see the header)
    if (0 <= consoleSaveBufferSize and consoleSaveBufferSize < MAX_CONSOLE_SAVE_BUFFER and
        c.FS_Read(&consoleSaveBuffer, consoleSaveBufferSize, f) == consoleSaveBufferSize)
    {
        @memset(consoleSaveBuffer[cast(usize, consoleSaveBufferSize)..], 0);
        const base: [*c]u8 = &consoleSaveBuffer;
        var text_p: [*c]u8 = base;
        var numLines: c_int = 0;
        var i: c_int = COMMAND_HISTORY - 1;
        while (0 <= i) : (i -= 1) {
            const h = &historyEditLines[cast(usize, i)];
            var token = c.COM_Parse(&text_p);
            if (token[0] == 0) break;
            h.cursor = atoi(token);
            token = c.COM_Parse(&text_p);
            if (token[0] == 0) break;
            h.scroll = atoi(token);
            token = c.COM_Parse(&text_p);
            if (token[0] == 0) break;
            const numChars = atoi(token);
            text_p += 1;
            const left = len0(base) - cast(c_int, @intFromPtr(text_p) - @intFromPtr(base));
            if (numChars < 0 or MAX_EDIT_LINE <= numChars or left < numChars) {
                c.Com_DPrintf(c.S_COLOR_YELLOW ++ "WARNING: probable corrupt history\n");
                break;
            }
            const n: usize = cast(usize, numChars);
            const to: [*]u8 = @ptrCast(&h.buffer);
            @memcpy(to[0..n], text_p[0..n]);
            h.buffer[n] = 0;
            // the cursor and scroll inside the line (see the header)
            if (h.cursor < 0 or numChars < h.cursor) h.cursor = numChars;
            if (h.scroll < 0 or h.cursor < h.scroll) h.scroll = 0;
            text_p += n;
            numLines += 1;
        }
        const from: usize = cast(usize, i + 1);
        const n: usize = cast(usize, numLines);
        std.mem.copyForwards(c.field_t, historyEditLines[0..n], historyEditLines[from..][0..n]);
        for (historyEditLines[n..]) |*h| c.Field_Clear(h);
        nextHistoryLine = numLines;
        historyLine = numLines;
    } else {
        c.Com_Printf("Couldn't read %s.\n", CONSOLE_HISTORY_FILE);
    }
    c.FS_FCloseFile(f);
}

/// CL_SaveConsoleHistory: newest first, as many as fit
pub export fn CL_SaveConsoleHistory() void {
    consoleSaveBuffer[0] = 0;
    const last = @rem(nextHistoryLine - 1, COMMAND_HISTORY);
    var i = last;
    while (true) {
        const h = &historyEditLines[cast(usize, i)];
        if (h.buffer[0] != 0) {
            const lineLength = len0(&h.buffer);
            const saveBufferLength = len0(&consoleSaveBuffer);
            const additionalLength = lineLength + cast(c_int, "999 999 999  ".len);
            if (saveBufferLength + additionalLength < MAX_CONSOLE_SAVE_BUFFER) {
                c.Q_strcat(&consoleSaveBuffer, MAX_CONSOLE_SAVE_BUFFER, c.va(@constCast("%d %d %d %s "), h.cursor, h.scroll, lineLength, &h.buffer));
            } else break;
        }
        i = @rem(i - 1 + COMMAND_HISTORY, COMMAND_HISTORY);
        if (i == last) break;
    }
    consoleSaveBufferSize = len0(&consoleSaveBuffer);
    const f = c.FS_FOpenFileWrite(CONSOLE_HISTORY_FILE);
    if (f == 0) {
        c.Com_Printf("Couldn't write %s.\n", CONSOLE_HISTORY_FILE);
        return;
    }
    if (c.FS_Write(&consoleSaveBuffer, consoleSaveBufferSize, f) < consoleSaveBufferSize)
        c.Com_Printf("Couldn't write %s.\n", CONSOLE_HISTORY_FILE);
    c.FS_FCloseFile(f);
}
