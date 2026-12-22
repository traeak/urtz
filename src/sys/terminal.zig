//! The console in the terminal the engine was started from, in Zig (port of a
//! part of code/unix/unix_main.c): a line that can be edited and completed,
//! with a history, which gives way to what is printed; or, when that is no
//! terminal, lines from a pipe, which a dedicated server obeys.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const c = @import("server_c");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern "c" fn signal(sig: c_int, handler: ?*const anyopaque) ?*const anyopaque;

const Field = c.field_t;

/// Whether the terminal is ours, key by key
var on = false;
/// As it was before
var found: std.c.termios = undefined;
var erase: c_int = 0;
var color = false;

var line: Field = std.mem.zeroes(Field);
/// How often it was hidden and not yet shown again
var hidden: usize = 0;

/// The last lines, the newest first
var history: [32]Field = undefined;
var history_len: usize = 0;
/// Which of them is shown, counted from 1; 0 for a line of one's own
var history_at: usize = 0;

pub fn put(fd: c_int, text: []const u8) void {
    var rest = text;
    while (rest.len != 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return; // (a terminal that is held up loses it: the game goes on)
        rest = rest[cast(usize, n)..];
    }
}

/// Reading from it doesn't wait for anything to come
pub fn setBlocking(blocking: bool) void {
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    const flags = std.c.fcntl(0, std.c.F.GETFL, @as(c_int, 0));
    _ = std.c.fcntl(0, std.c.F.SETFL, if (blocking) flags & ~nonblock else flags | nonblock);
}

// ---- the line ----------------------------------------------------------------

/// tty_Hide: takes the line off the screen, to print something else
pub fn hide() void {
    if (!on) return;
    if (hidden == 0) {
        for (0..cast(usize, @max(0, line.cursor))) |_| put(1, "\x08 \x08");
    }
    hidden += 1;
}

/// tty_Show
pub fn show() void {
    if (!on) return;
    hidden -= 1;
    if (hidden == 0) put(1, line.buffer[0..cast(usize, @max(0, line.cursor))]);
}

fn replace(new: ?*const Field) void {
    hide();
    if (new) |field| line = field.* else c.Field_Clear(&line);
    show();
}

fn remember() void {
    std.mem.copyBackwards(Field, history[1..], history[0 .. history.len - 1]);
    history[0] = line;
    history_len = @min(history_len + 1, history.len);
    history_at = 0;
}

// ---- keys ----------------------------------------------------------------------

fn readKey() ?i8 {
    var key: [1]u8 = undefined;
    return if (0 < std.c.read(0, &key, 1)) @bitCast(key[0]) else null;
}

/// Drops what else has come: the rest of a sequence that isn't known
fn flush() void {
    while (readKey() != null) {}
}

/// Takes one key; the line, when that ends it.  (Keys past 127 are taken for
/// control characters on every processor.)
fn typed() ?[]const u8 {
    const static = struct {
        var text: [c.MAX_EDIT_LINE]u8 = undefined;
    };
    var key = readKey() orelse return null;
    if (key == erase or key == 127 or key == 8) {
        if (0 < line.cursor) {
            line.cursor -= 1;
            line.buffer[cast(usize, line.cursor)] = 0;
            put(1, "\x08 \x08");
        }
        return null;
    }
    if (key == '\n') {
        remember();
        const text = std.mem.sliceTo(&line.buffer, 0);
        @memcpy(static.text[0..text.len], text);
        c.Field_Clear(&line);
        put(1, "\n");
        return static.text[0..text.len];
    }
    if (key == '\t') {
        hide();
        c.Field_AutoComplete(&line);
        show();
        return null;
    }
    if (key < ' ' and key != 0) {
        // the arrows of a VT 100: ESC [ A, or ESC O A
        sequence: {
            key = readKey() orelse break :sequence;
            if (key != '[' and key != 'O') break :sequence;
            key = readKey() orelse break :sequence;
            switch (key) {
                'A' => {
                    if (history_at < history_len) {
                        history_at += 1;
                        replace(&history[history_at - 1]);
                    }
                    flush();
                    return null;
                },
                'B' => {
                    history_at -|= 1;
                    replace(if (history_at == 0) null else &history[history_at - 1]);
                    flush();
                    return null;
                },
                'C', 'D' => return null, // (no way along the line)
                else => {},
            }
        }
        Com_DPrintf("droping ISCTL sequence: %d, tty_erase: %d\n", @as(c_int, key), erase);
        flush();
        return null;
    }
    if (line.buffer.len - 1 <= cast(usize, line.cursor)) return null; // full
    line.buffer[cast(usize, line.cursor)] = @bitCast(key);
    line.cursor += 1;
    put(1, &.{@bitCast(key)});
    return null;
}

// ---- a pipe ----------------------------------------------------------------------

var ended = false;
/// Read, but not yet a whole line
var pending: [c.MAX_STRING_CHARS - 1]u8 = undefined;
var pending_len: usize = 0;

/// The whole lines that have come, without the last one's end; or what there
/// is, if no more of it can come
fn piped() ?[]const u8 {
    const static = struct {
        var text: [c.MAX_STRING_CHARS - 1]u8 = undefined;
    };
    var fds = [_]std.c.pollfd{.{ .fd = 0, .events = std.c.POLL.IN, .revents = 0 }};
    if (!ended and 0 < std.c.poll(&fds, 1, 0)) {
        const n = std.c.read(0, pending[pending_len..].ptr, pending.len - pending_len);
        if (n == 0) ended = true;
        if (0 < n) pending_len += cast(usize, n);
    }
    const len = if (std.mem.findScalarLast(u8, pending[0..pending_len], '\n')) |end|
        end + 1
    else if (ended or pending_len == pending.len)
        pending_len
    else
        0;
    if (len == 0) return null;
    @memcpy(static.text[0..len], pending[0..len]);
    pending_len -= len;
    std.mem.copyForwards(u8, pending[0..pending_len], pending[len..][0..pending_len]);
    const text = static.text[0 .. len - @intFromBool(static.text[len - 1] == '\n')];
    return std.mem.sliceTo(text, 0);
}

// ---- for the engine -----------------------------------------------------------------

/// Sys_ConsoleInput: what was entered, if anything; good until the next call
pub fn input() ?[]const u8 {
    if (on) return typed();
    if (c.com_dedicated == null or c.com_dedicated.*.value == 0) return null;
    return piped();
}

/// Sys_ConsoleInputInit: a terminal is used as one unless ttycon is 0
pub fn init() void {
    // in the background, touching the terminal would stop the process
    const ignore: ?*const anyopaque = @ptrFromInt(1); // SIG_IGN
    _ = signal(cast(c_int, @backingInt(std.c.SIG.TTIN)), ignore);
    _ = signal(cast(c_int, @backingInt(std.c.SIG.TTOU)), ignore);

    on = false;
    const ttycon = c.Cvar_Get("ttycon", "1", 0);
    if (ttycon == null or ttycon.*.value == 0) return;
    if (std.c.isatty(0) != 1) {
        Com_Printf("stdin is not a tty, tty console mode failed\n");
        c.Cvar_Set("ttycon", "0");
        return;
    }
    Com_Printf("Started tty console (use +set ttycon 0 to disable)\n");
    c.Field_Clear(&line);
    _ = std.c.tcgetattr(0, &found);
    const V = std.c.V;
    erase = found.cc[@backingInt(V.ERASE)];
    var ours = found;
    ours.lflag.ECHO = false;
    ours.lflag.ICANON = false; // (key by key)
    ours.iflag.ISTRIP = false;
    ours.iflag.INPCK = false;
    ours.cc[@backingInt(V.MIN)] = 1;
    ours.cc[@backingInt(V.TIME)] = 0;
    _ = std.c.tcsetattr(0, .DRAIN, &ours);
    on = true;

    const ansicolor = c.Cvar_Get("ttycon_ansicolor", "0", c.CVAR_ARCHIVE);
    color = ansicolor != null and ansicolor.*.value != 0;
}

/// Sys_ConsoleInputShutdown: never leave without it, or the terminal stays as
/// the console wants it
pub fn shutdown() void {
    if (!on) return;
    Com_Printf("Shutdown tty console\n");
    _ = std.c.tcsetattr(0, .DRAIN, &found);
}

// ---- printing --------------------------------------------------------------------------

/// Sys_ANSIColorify: ^1 and the like as the terminal has it
fn colorify(message: []const u8, buffer: []u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < message.len) : (i += 1) {
        const text: []const u8 = switch (message[i]) {
            '\n' => "\x1b[0m\n",
            c.Q_COLOR_ESCAPE => code: {
                i += 1;
                if (message.len <= i) break;
                break :code switch (message[i]) {
                    c.COLOR_BLACK => "\x1b[30m",
                    c.COLOR_RED => "\x1b[31m",
                    c.COLOR_GREEN => "\x1b[32m",
                    c.COLOR_YELLOW => "\x1b[33m",
                    c.COLOR_BLUE => "\x1b[34m",
                    c.COLOR_CYAN => "\x1b[36m",
                    c.COLOR_MAGENTA => "\x1b[35m",
                    c.COLOR_WHITE => "\x1b[0m",
                    else => "",
                };
            },
            else => message[i..][0..1],
        };
        const n = @min(text.len, buffer.len - len);
        @memcpy(buffer[len..][0..n], text[0..n]);
        len += n;
    }
    return buffer[0..len];
}

/// Sys_Print: on stderr, the line being edited below it
pub export fn Sys_Print(message: [*:0]const u8) void {
    hide();
    const text = std.mem.span(message);
    if (on and color) {
        var buffer: [c.MAXPRINTMSG * 5 - 1]u8 = undefined; // (a newline becomes 5)
        put(2, colorify(text, &buffer));
    } else put(2, text);
    show();
}
