//! The console: Zig replacement for code/client/cl_console.c.  The text
//! printed (CL_ConsolePrint) goes into a ring of lines, wrapped and
//! coloured, with the last few kept a while for the notify lines over the
//! game; the console slides in over half the screen with its scrollback,
//! a scroll bar, the version and the input line after a clock; and the
//! toggleconsole, messagemode (1 to 4), clear and condump commands.  The
//! client state comes from code/client/client.h, translated by build.zig.
//!
//! The same as the C, which src/client/keys_test.zig compares against
//! (code/client/cl_console.c with these bugs fixed the same way):
//!  - A printed byte past 127 went into the ring sign extended (a char is
//!    signed), its colour bits all set, and the full console looked up
//!    g_color_table[-1] for it.  The byte goes in as a byte now.
//!
//! Known and not fixed (the same in both): condump writes any file name
//! under the home path (a .cfg too); the notify lines show colours 8 and
//! 9 as 0 and 1; and coordinates past an int's range (cl_conXOffset near
//! its end) are where x86 puts them, INT_MIN.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");
const keys = @import("keys.zig");

extern fn strlen(s: [*c]const u8) usize;

const qtrue = c.qtrue;
const qfalse = c.qfalse;
const SMALLCHAR_WIDTH = c.SMALLCHAR_WIDTH;
const SMALLCHAR_HEIGHT = c.SMALLCHAR_HEIGHT;
const BIGCHAR_WIDTH = c.BIGCHAR_WIDTH;
const BIGCHAR_HEIGHT = c.BIGCHAR_HEIGHT;
const SCREEN_WIDTH = c.SCREEN_WIDTH;
const SCREEN_HEIGHT = c.SCREEN_HEIGHT;

export var g_console_field_width: c_int = 78;

const NUM_CON_TIMES = 4;
const CON_TEXTSIZE = 32768;
const CON_MARGIN = 8;
const CON_PADDING = 4;
const DEFAULT_CONSOLE_WIDTH = 78;

export var con_width: c_int = SCREEN_WIDTH;
export var con_marginX: c_int = 0;
export var con_marginY: c_int = 0;
export var con_paddingX: c_int = 0;
export var con_paddingY: c_int = 0;
export var opacityMult: f32 = 1;
export var targetOpacityMult: f32 = 1;

/// console_t
pub const Console = extern struct {
    initialized: c.qboolean,
    text: [CON_TEXTSIZE]c_short,
    /// the line the next print goes in
    current: c_int,
    /// where in it
    x: c_int,
    /// the bottom line shown
    display: c_int,
    /// characters across
    linewidth: c_int,
    /// lines in the scrollback
    totallines: c_int,
    /// for wide screens
    xadjust: f32,
    /// approaches finalFrac
    displayFrac: f32,
    /// 0 to 1: the part of the screen the console takes
    finalFrac: f32,
    /// in scanlines
    vislines: c_int,
    /// cls.realtime of each notify line's print
    times: [NUM_CON_TIMES]c_int,
    color: c.vec4_t,
};

pub var con: Console = std.mem.zeroes(Console);

export var con_bgAlpha: [*c]c.cvar_t = null;
export var con_notifytime: [*c]c.cvar_t = null;

/// ColorIndex
fn colorIndex(ch: c_int) c_int {
    return @rem(ch - '0', 10);
}

const white_index = 7; // ColorIndex(COLOR_WHITE)
const white: c_short = white_index << 8 | ' ';

/// A float as an int, where x86 puts it (INT_MIN past an int's range)
fn cvtt(f: anytype) c_int {
    if (std.math.isNan(f)) return std.math.minInt(c_int);
    if (2147483648.0 <= f or f < -2147483648.0) return std.math.minInt(c_int);
    return cast(c_int, f);
}

fn float(i: anytype) f32 {
    return cast(f32, i);
}

/// Con_RE_SetColor: the colour, faded with the console
fn setColor(colour: ?*const [4]f32) void {
    if (colour) |col| {
        var cc = col.*;
        cc[3] = col[3] * opacityMult;
        c.re.SetColor.?(&cc);
    } else {
        c.re.SetColor.?(null);
    }
}

/// SCR_AdjustedFillRect
fn fillRect(x: f32, y: f32, width: f32, height: f32, color: *const [4]f32) void {
    var cc = color.*;
    cc[3] = color[3] * opacityMult;
    c.SCR_FillRect(x, y, width, height, &cc);
}

/// Con_ToggleConsole_f
export fn Con_ToggleConsole_f() void {
    // closing a full screen console restarts the demo loop
    if (c.cls.state == c.CA_DISCONNECTED and c.cls.keyCatchers == c.KEYCATCH_CONSOLE) {
        c.CL_StartDemoLoop();
        return;
    }
    c.Field_Clear(&keys.g_consoleField);
    keys.g_consoleField.widthInChars = g_console_field_width;
    Con_ClearNotify();
    c.cls.keyCatchers ^= c.KEYCATCH_CONSOLE;
}

/// The chat line, to everyone or the team
fn messageMode(team: bool, width: c_int) void {
    keys.chat_playerNum = -1;
    keys.chat_team = @intFromBool(team);
    c.Field_Clear(&keys.chatField);
    keys.chatField.widthInChars = width;
    c.cls.keyCatchers ^= c.KEYCATCH_MESSAGE;
}

fn messageMode1() callconv(.c) void {
    messageMode(false, 30);
}

fn messageMode2() callconv(.c) void {
    messageMode(true, 25);
}

/// The chat line to one player, the cgame's choice
fn messageModeTo(call: c_int) void {
    keys.chat_playerNum = @truncate(c.VM_Call(c.cgvm, call));
    if (keys.chat_playerNum < 0 or c.MAX_CLIENTS <= keys.chat_playerNum) {
        keys.chat_playerNum = -1;
        return;
    }
    keys.chat_team = qfalse;
    c.Field_Clear(&keys.chatField);
    keys.chatField.widthInChars = 30;
    c.cls.keyCatchers ^= c.KEYCATCH_MESSAGE;
}

/// to the player under the crosshair
fn messageMode3() callconv(.c) void {
    messageModeTo(c.CG_CROSSHAIR_PLAYER);
}

/// to the last attacker
fn messageMode4() callconv(.c) void {
    messageModeTo(c.CG_LAST_ATTACKER);
}

export fn Con_Clear_f() void {
    @memset(&con.text, white);
    Con_Bottom();
}

/// Con_Dump_f: the console's text to a file
fn dump() callconv(.c) void {
    if (c.Cmd_Argc() != 2) {
        c.Com_Printf("Usage: condump <filename>\n");
        return;
    }
    const f = c.FS_FOpenFileWrite(c.Cmd_Argv(1));
    if (f == 0) {
        c.Com_Printf("ERROR: couldn't open %s.\n", c.Cmd_Argv(1));
        return;
    }
    const w: usize = cast(usize, con.linewidth);
    // from the first line not empty
    var l = con.current - con.totallines + 1;
    while (l <= con.current) : (l += 1) {
        const line = lineAt(l);
        var x: usize = 0;
        while (x < w and line[x] & 0xff == ' ') x += 1;
        if (x != w) break;
    }
    var buffer: [1024]u8 = undefined;
    buffer[w] = 0;
    while (l <= con.current) : (l += 1) {
        const line = lineAt(l);
        for (0..w) |i| buffer[i] = @truncate(@as(c_ushort, @bitCast(line[i])));
        // without the spaces at the end
        var x: usize = w;
        while (0 < x and buffer[x - 1] == ' ') : (x -= 1) buffer[x - 1] = 0;
        c.Q_strcat(&buffer, buffer.len, "\n");
        _ = c.FS_Write(&buffer, cast(c_int, strlen(&buffer)), f);
    }
    c.FS_FCloseFile(f);
    c.Com_Printf("Dumped console text to %s.\n", c.Cmd_Argv(1));
}

/// The ring's line l
fn lineAt(l: c_int) [*]c_short {
    const at: usize = cast(usize, @rem(l, con.totallines) * con.linewidth);
    return @ptrCast(&con.text[at]);
}

export fn Con_ClearNotify() void {
    con.times = .{ 0, 0, 0, 0 };
}

/// Con_CheckResize: the text again for a new line width
export fn Con_CheckResize() void {
    var width: c_int = (SCREEN_WIDTH / SMALLCHAR_WIDTH) * 2;
    if (width == con.linewidth) return;
    if (width < 1) {
        // no video yet
        width = DEFAULT_CONSOLE_WIDTH;
        con.linewidth = width;
        con.totallines = @divTrunc(CON_TEXTSIZE, con.linewidth);
        @memset(&con.text, white);
    } else {
        const oldwidth = con.linewidth;
        con.linewidth = width;
        const oldtotallines = con.totallines;
        con.totallines = @divTrunc(CON_TEXTSIZE, con.linewidth);
        const numlines = @min(oldtotallines, con.totallines);
        const numchars = @min(oldwidth, con.linewidth);
        const tbuf = con.text;
        @memset(&con.text, white);
        var i: c_int = 0;
        while (i < numlines) : (i += 1) {
            var j: c_int = 0;
            while (j < numchars) : (j += 1) {
                con.text[cast(usize, (con.totallines - 1 - i) * con.linewidth + j)] =
                    tbuf[cast(usize, @rem(con.current - i + oldtotallines, oldtotallines) * oldwidth + j)];
            }
        }
        Con_ClearNotify();
    }
    con.current = con.totallines - 1;
    con.display = con.current;
}

/// Con_Init
export fn Con_Init() void {
    con_bgAlpha = c.Cvar_Get("con_bgAlpha", "96", c.CVAR_ARCHIVE);
    con_notifytime = c.Cvar_Get("con_notifytime", "3", 0);
    c.Field_Clear(&keys.g_consoleField);
    keys.g_consoleField.widthInChars = g_console_field_width;
    for (&keys.historyEditLines) |*h| {
        c.Field_Clear(h);
        h.widthInChars = g_console_field_width;
    }
    keys.CL_LoadConsoleHistory();
    c.Cmd_AddCommand("toggleconsole", &Con_ToggleConsole_f);
    c.Cmd_AddCommand("messagemode", &messageMode1);
    c.Cmd_AddCommand("messagemode2", &messageMode2);
    c.Cmd_AddCommand("messagemode3", &messageMode3);
    c.Cmd_AddCommand("messagemode4", &messageMode4);
    c.Cmd_AddCommand("clear", &Con_Clear_f);
    c.Cmd_AddCommand("condump", &dump);
}

/// Con_Linefeed
fn linefeed(skipnotify: bool) void {
    // the time, for the notify lines
    if (0 <= con.current) con.times[cast(usize, @rem(con.current, NUM_CON_TIMES))] = if (skipnotify) 0 else c.cls.realtime;
    con.x = 0;
    if (con.display == con.current) con.display += 1;
    con.current += 1;
    @memset(lineAt(con.current)[0..cast(usize, con.linewidth)], white);
}

fn isColorString(p: [*c]const u8) bool {
    return p[0] == c.Q_COLOR_ESCAPE and p[1] != 0 and '0' <= p[1] and p[1] <= '9';
}

/// CL_ConsolePrint: into the ring, wrapped at words; all printing goes
/// through here, to be logged; with no console up it shows at the top of
/// the game
export fn CL_ConsolePrint(txt_in: [*c]u8) void {
    var txt = txt_in;
    var skipnotify = false;
    // shown in the console, not in the notify lines (from RTCW)
    if (c.Q_strncmp(txt, "[skipnotify]", 12) == 0) {
        skipnotify = true;
        txt += 12;
    }
    // some demos show nothing on the console
    if (c.cl_noprint != null and c.cl_noprint.*.integer != 0) return;
    if (con.initialized == 0) {
        con.color = .{ 1.0, 1.0, 1.0, 1.0 };
        con.linewidth = -1;
        Con_CheckResize();
        con.initialized = qtrue;
    }

    var color: c_int = white_index;
    while (txt[0] != 0) {
        const ch: c_int = @as(i8, @bitCast(txt[0]));
        if (isColorString(txt)) {
            color = colorIndex(txt[1]);
            txt += 2;
            continue;
        }
        // the word's length
        var l: c_int = 0;
        while (l < con.linewidth) : (l += 1) {
            if (@as(i8, @bitCast(txt[cast(usize, l)])) <= ' ') break;
        }
        // word wrap
        if (l != con.linewidth and con.linewidth <= con.x + l) linefeed(skipnotify);
        const byte = txt[0];
        txt += 1;
        switch (ch) {
            '\n' => linefeed(skipnotify),
            '\r' => con.x = 0,
            else => {
                // the character (its byte: see the header) and on
                const y = @rem(con.current, con.totallines);
                con.text[cast(usize, y * con.linewidth + con.x)] = @bitCast(cast(c_ushort, color << 8 | byte));
                con.x += 1;
                if (con.linewidth <= con.x) {
                    linefeed(skipnotify);
                    con.x = 0;
                }
            },
        }
    }

    // the time, for the notify lines
    if (0 <= con.current) {
        if (skipnotify) {
            var prev = @rem(con.current, NUM_CON_TIMES) - 1;
            if (prev < 0) prev = NUM_CON_TIMES - 1;
            con.times[cast(usize, prev)] = 0;
        } else {
            con.times[cast(usize, @rem(con.current, NUM_CON_TIMES))] = c.cls.realtime;
        }
    }
}

// ---- drawing ----------------------------------------------------------------

/// Con_DrawInput: the input line after a clock
fn drawInput() void {
    if (c.cls.state != c.CA_DISCONNECTED and c.cls.keyCatchers & c.KEYCATCH_CONSOLE == 0) return;
    var now: c.qtime_t = undefined;
    _ = c.Com_RealTime(&now);
    const y = con.vislines - (SMALLCHAR_HEIGHT * 2) + 6;
    const prompt = c.va(@constCast("[%02i:%02i:%02i] "), now.tm_hour, now.tm_min, now.tm_sec);
    const length: c_int = cast(c_int, strlen(prompt));
    const col = [4]f32{ con.color[0], con.color[1], con.color[2], 0.20 };
    setColor(&col);
    var i: c_int = 0;
    while (i < length) : (i += 1)
        c.SCR_DrawSmallChar(i * SMALLCHAR_WIDTH +% con_marginX +% con_paddingX, y + CON_MARGIN * 2, prompt[cast(usize, i)]);
    setColor(&con.color);
    if (opacityMult != 0) {
        const x = (length * SMALLCHAR_WIDTH) +% con_marginX +% con_paddingX;
        const width = c.cls.glconfig.vidWidth -% (con_marginX *% 2) -% (con_paddingX *% 2) -% (3 * SMALLCHAR_WIDTH) -% 300;
        keys.Field_Draw(&keys.g_consoleField, x, y + CON_MARGIN * 2, width, qtrue);
    }
}

/// Con_DrawNotify: the last few lines, over the top of the game
export fn Con_DrawNotify() void {
    var currentColor: c_int = 7;
    c.re.SetColor.?(&c.g_color_table[cast(usize, currentColor)]);
    var v: c_int = 0;
    var i = con.current - NUM_CON_TIMES + 1;
    while (i <= con.current) : (i += 1) {
        if (i < 0) continue;
        var time = con.times[cast(usize, @rem(i, NUM_CON_TIMES))];
        if (time == 0) continue;
        time = c.cls.realtime -% time;
        if (con_notifytime.*.value * 1000 < float(time)) continue;
        const text = lineAt(i);
        if (c.cl.snap.ps.pm_type != c.PM_INTERMISSION and c.cls.keyCatchers & (c.KEYCATCH_UI | c.KEYCATCH_CGAME) != 0) continue;
        var x: c_int = 0;
        while (x < con.linewidth) : (x += 1) {
            const t = text[cast(usize, x)];
            if (t & 0xff == ' ') continue;
            if ((t >> 8) & 7 != currentColor) {
                currentColor = (t >> 8) & 7;
                c.re.SetColor.?(&c.g_color_table[cast(usize, currentColor)]);
            }
            c.SCR_DrawSmallChar(cvtt(float(c.cl_conXOffset.*.integer) + con.xadjust + float((x + 1) * SMALLCHAR_WIDTH)), v, t & 0xff);
        }
        v += SMALLCHAR_HEIGHT;
    }
    c.re.SetColor.?(null);
    if (c.cls.keyCatchers & (c.KEYCATCH_UI | c.KEYCATCH_CGAME) != 0) return;

    // the chat line
    if (c.cls.keyCatchers & c.KEYCATCH_MESSAGE != 0) {
        var skip: c_int = undefined;
        if (keys.chat_team != 0) {
            c.SCR_DrawBigString(7, v, "say_team:", 1.0);
            skip = 10;
        } else {
            c.SCR_DrawBigString(7, v, "say:", 1.0);
            skip = 5;
        }
        keys.Field_BigDraw(&keys.chatField, skip * BIGCHAR_WIDTH, v, SCREEN_WIDTH - (skip + 1) * BIGCHAR_WIDTH, qtrue);
        v += BIGCHAR_HEIGHT;
    }
}

/// Con_DrawSolidConsole: the console over the top frac of the screen
fn drawSolidConsole(frac: f32) void {
    var lines = cvtt(float(c.cls.glconfig.vidHeight) * frac);
    if (lines <= 0) return;
    if (c.cls.glconfig.vidHeight < lines) lines = c.cls.glconfig.vidHeight;

    // the text centred on wide screens
    con.xadjust = 0;
    c.SCR_AdjustFrom640(&con.xadjust, null, null, null);

    const alpha = con_bgAlpha.*.integer;
    const bgColor = [4]f32{ 0.0, 0.0, 0.0, if (0 <= alpha and alpha <= 100) cast(f32, cast(f64, alpha) / 100.0) else 0.96 };

    // the background
    var y = cvtt(frac * SCREEN_HEIGHT - 2);
    if (1 <= y) fillRect(CON_MARGIN, CON_MARGIN, float(con_width), float(y), &bgColor);

    // the border
    var borderColor = [4]f32{ 0.90, 0.42, 0.13, 1.00 };
    const conHeight = 240;
    fillRect(CON_MARGIN, CON_MARGIN, float(con_width), 1, &borderColor);
    fillRect(CON_MARGIN, CON_MARGIN, 1, conHeight - 1, &borderColor);
    fillRect(float(CON_MARGIN + con_width - 1), CON_MARGIN, 1, conHeight - 1, &borderColor);
    fillRect(CON_MARGIN, CON_MARGIN + conHeight - 2, float(con_width), 1, &borderColor);

    // the version
    borderColor[3] = opacityMult;
    setColor(&borderColor);
    const version = c.va(@constCast("%s %s"), c.SVN_VERSION, c.Cvar_VariableString("ui_modversion"));
    const vx: u64 = @as(u64, @bitCast(@as(i64, c.cls.glconfig.vidWidth -% con_marginX -% con_paddingX))) -% SMALLCHAR_WIDTH * strlen(version);
    c.SCR_DrawSmallStringExt(@bitCast(@as(u32, @truncate(vx))), lines - (SMALLCHAR_HEIGHT + SMALLCHAR_HEIGHT / 2) + CON_MARGIN, version, &borderColor, qtrue);

    con.vislines = lines;
    const rows = @divTrunc(lines - SMALLCHAR_WIDTH, SMALLCHAR_WIDTH);
    y = lines - (SMALLCHAR_HEIGHT * 3);
    var row = con.display;
    if (con.x == 0) row -= 1;

    // the scroll bar
    if (con.displayFrac == con.finalFrac) {
        const total_lines = con.current;
        const cursor_height = cvtt(float(rows) / float(total_lines) * 180);
        const cursor_pos = cvtt(float(con.display) / float(total_lines) * float(180 -% cursor_height));
        var bg_col = [4]f32{ 1.00, 1.00, 1.00, 0.20 };
        fillRect(628 - CON_MARGIN, CON_MARGIN + 30, 2, 180, &bg_col);
        bg_col[3] = 0.8;
        fillRect(628 - CON_MARGIN, float(CON_MARGIN + 30 +% cursor_pos), 2, float(cursor_height), &bg_col);
    }

    // the text
    var curColor: c_int = 7;
    setColor(&c.g_color_table[cast(usize, curColor)]);
    var i: c_int = 0;
    while (i < rows) : ({
        i += 1;
        y -= SMALLCHAR_HEIGHT;
        row -= 1;
    }) {
        if (y < CON_MARGIN / 8) break;
        if (row < 0) break;
        if (con.totallines <= con.current - row) continue; // past where the scrollback wraps
        const text = lineAt(row);
        var x: c_int = 0;
        while (x < con.linewidth) : (x += 1) {
            const t = text[cast(usize, x)];
            if (t & 0xff == ' ') continue;
            if ((t >> 8) & 7 != curColor) {
                curColor = @rem(t >> 8, 10);
                setColor(&c.g_color_table[cast(usize, curColor)]);
            }
            c.SCR_DrawSmallChar(x * SMALLCHAR_WIDTH +% con_marginX +% con_paddingX, y +% CON_MARGIN * 2, t & 0xff);
        }
    }

    // the input line
    drawInput();
    setColor(null);
}

/// Con_DrawConsole
export fn Con_DrawConsole() void {
    // the width, after a mode change
    Con_CheckResize();
    // disconnected: full screen
    if (c.cls.state == c.CA_DISCONNECTED and c.cls.keyCatchers & (c.KEYCATCH_UI | c.KEYCATCH_CGAME) == 0) {
        drawSolidConsole(1.0);
        return;
    }
    if (con.displayFrac != 0) {
        drawSolidConsole(con.displayFrac);
    } else if (c.cls.state == c.CA_ACTIVE) {
        // the notify lines
        Con_DrawNotify();
    }
}

/// Con_RunConsole: fades the console in or out
export fn Con_RunConsole() void {
    const w: f64 = cast(f64, c.cls.glconfig.vidWidth);
    const h: f64 = cast(f64, c.cls.glconfig.vidHeight);
    con_width = SCREEN_WIDTH - CON_MARGIN * 2;
    con_marginX = cvtt(CON_MARGIN * (w / 640.0));
    con_marginY = cvtt(CON_MARGIN * (h / 480.0));
    con_paddingX = cvtt(CON_PADDING * (w / 640.0));
    con_paddingY = cvtt(CON_PADDING * (h / 480.0));

    if (c.cls.keyCatchers & c.KEYCATCH_CONSOLE != 0) {
        con.finalFrac = 0.5; // half the screen
        targetOpacityMult = 1;
    } else {
        con.finalFrac = 0;
        targetOpacityMult = 0;
    }
    const moveDist: f32 = cast(f32, cast(f64, c.cls.realFrametime) * 0.005);
    if (targetOpacityMult < opacityMult) {
        opacityMult -= moveDist;
        if (opacityMult < targetOpacityMult) opacityMult = targetOpacityMult;
    } else if (opacityMult < targetOpacityMult) {
        opacityMult += moveDist;
        if (targetOpacityMult < opacityMult) opacityMult = targetOpacityMult;
    }
    con.finalFrac = 0.5;
    con.displayFrac = if (targetOpacityMult == 0 and opacityMult == 0) 0 else con.finalFrac;
}

export fn Con_PageUp() void {
    con.display -= 2;
    if (con.totallines <= con.current - con.display) con.display = con.current - con.totallines + 1;
}

export fn Con_PageDown() void {
    con.display += 2;
    if (con.current < con.display) con.display = con.current;
}

export fn Con_Top() void {
    con.display = con.totallines;
    if (con.totallines <= con.current - con.display) con.display = con.current - con.totallines + 1;
}

export fn Con_Bottom() void {
    con.display = con.current;
}

export fn Con_Close() void {
    if (c.com_cl_running.*.integer == 0) return;
    c.Field_Clear(&keys.g_consoleField);
    Con_ClearNotify();
    c.cls.keyCatchers &= ~@as(c_int, c.KEYCATCH_CONSOLE);
    con.finalFrac = 0;
    con.displayFrac = 0;
}
