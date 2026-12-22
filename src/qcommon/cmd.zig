//! The command buffer and the commands, in Zig (port of code/qcommon/cmd.c):
//! the text waiting to run, cut into lines at a newline or at a ; outside
//! quotes; the tokenizer every command line, rcon and server command goes
//! through; and the table of commands with what runs them.
//!
//! The same as the C, which src/qcommon/cmd_test.zig compares against, with
//! these bugs fixed the same way:
//!  - A line longer than 1023 characters was cut, and what was past the cut
//!    then ran as a command of its own: text from a cvar (vstr) or a bind
//!    could carry commands that way.  Now it is dropped with the line.
//!  - Cmd_Args put up to 8 KB of arguments into a 1 KB buffer, and
//!    Cmd_ArgsFrom could also go past its own; both are cut now.
//!  - The tokenizer read the text itself and not its copy, which is cut to
//!    8191 characters: a longer text went past the end of cmd_tokenized.
//!  - "wait" with a number below 0 held the buffer back for good.
//!
//! Bytes from 128 up count as spaces between tokens, as they did with the
//! C on x86 (char is signed there); on arm64 the C took them as letters.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const c = @import("server_c");
const cvar = @import("cvar.zig");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn va(format: [*:0]const u8, ...) [*c]u8;

const max_cmd_buffer = 131072; // doubled from Quake 3's, for longer configs
const max_cmd_line = 1024;

// ---- the command buffer --------------------------------------------------
var cmd_wait: c_int = 0;
var cmd_text_buf: [max_cmd_buffer]u8 = undefined;
var cmd_size: usize = 0; // what is in the buffer
var cmd_max: usize = 0; // 0 until Cbuf_Init: nothing fits before

/// A byte that ends a token: 0, a space or a control character, and the
/// bytes from 128 up (C's signed char on x86)
fn isSpace(b: u8) bool {
    return @as(i8, @bitCast(b)) <= ' ';
}

/// The rest of the buffer waits for the next frame (or n frames): lets a
/// bind press, wait and release
export fn Cmd_Wait_f() callconv(.c) void {
    if (Cmd_Argc() == 2) {
        cmd_wait = c.atoi(Cmd_Argv(1));
        if (cmd_wait < 0) cmd_wait = 0; // it would hold the buffer back for good
    } else {
        cmd_wait = 1;
    }
}

export fn Cbuf_Init() void {
    cmd_max = max_cmd_buffer;
    cmd_size = 0;
}

/// Text at the end of the buffer, without a newline added
export fn Cbuf_AddText(text: [*:0]const u8) void {
    const l = std.mem.len(text);
    if (cmd_max <= cmd_size + l) {
        Com_Printf("Cbuf_AddText: overflow\n");
        return;
    }
    @memcpy(cmd_text_buf[cmd_size..][0..l], text[0..l]);
    cmd_size += l;
}

/// Text before the rest of the buffer, so it runs right after the command
/// running now; a newline is added
export fn Cbuf_InsertText(text: [*:0]const u8) void {
    const len = std.mem.len(text) + 1;
    if (cmd_max < len + cmd_size) {
        Com_Printf("Cbuf_InsertText overflowed\n");
        return;
    }
    std.mem.copyBackwards(u8, cmd_text_buf[len..][0..cmd_size], cmd_text_buf[0..cmd_size]);
    @memcpy(cmd_text_buf[0 .. len - 1], text[0 .. len - 1]);
    cmd_text_buf[len - 1] = '\n';
    cmd_size += len;
}

export fn Cbuf_ExecuteText(exec_when: c_int, text: [*c]const u8) void {
    switch (exec_when) {
        c.EXEC_NOW => if (text != null and text[0] != 0) Cmd_ExecuteString(text) else Cbuf_Execute(),
        c.EXEC_INSERT => Cbuf_InsertText(text),
        c.EXEC_APPEND => Cbuf_AddText(text),
        else => Com_Error(c.ERR_FATAL, "Cbuf_ExecuteText: bad exec_when"),
    }
}

/// Runs the buffer, line by line, until it is empty or a wait holds the rest
export fn Cbuf_Execute() void {
    var line: [max_cmd_line]u8 = undefined;
    while (cmd_size != 0) {
        if (cmd_wait != 0) {
            // what is left waits for the next frame
            cmd_wait -= 1;
            break;
        }

        // the end of the line: a newline, or a ; outside quotes
        const text = cmd_text_buf[0..cmd_size];
        var quotes: usize = 0;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '"') quotes += 1;
            if (quotes & 1 == 0 and text[i] == ';') break;
            if (text[i] == '\n' or text[i] == '\r') break;
        }

        // a line too long is cut short; what is past the cut goes with it
        const len = @min(i, max_cmd_line - 1);
        @memcpy(line[0..len], text[0..len]);
        line[len] = 0;

        // out of the buffer before it runs: the command can put more in
        if (i == cmd_size) {
            cmd_size = 0;
        } else {
            i += 1;
            cmd_size -= i;
            std.mem.copyForwards(u8, cmd_text_buf[0..cmd_size], cmd_text_buf[i..][0..cmd_size]);
        }

        Cmd_ExecuteString(&line);
    }
}

// ---- the script commands -------------------------------------------------

/// exec <file>: runs a config file, before the rest of the buffer
export fn Cmd_Exec_f() callconv(.c) void {
    if (Cmd_Argc() != 2) {
        Com_Printf("exec <filename> : execute a script file\n");
        return;
    }
    var filename: [c.MAX_QPATH]u8 = undefined;
    c.Q_strncpyz(&filename, Cmd_Argv(1), filename.len);
    c.COM_DefaultExtension(&filename, filename.len, ".cfg");
    var f: ?*anyopaque = null;
    _ = c.FS_ReadFile(&filename, &f);
    const text: [*c]u8 = @ptrCast(f orelse {
        Com_Printf("couldn't exec %s\n", Cmd_Argv(1));
        return;
    });
    Com_Printf("execing %s\n", Cmd_Argv(1));
    Cbuf_InsertText(text);
    c.FS_FreeFile(f);
}

var pushed = false;

/// +vstr / -vstr <on press> <on release>: runs one cvar's text when the key
/// goes down and the other's when it comes up (5 arguments with the key's)
export fn Cmd_PVstr_f() callconv(.c) void {
    if (Cmd_Argc() != 5) {
        Com_Printf("+vstr <variablename1> <variablename2>: execute a variable command on key press and release\n");
        return;
    }
    var v: [*c]u8 = null;
    switch (Cmd_Argv(0)[0]) {
        '+' => {
            v = cvar.Cvar_VariableString(Cmd_Argv(1));
            pushed = true;
        },
        '-' => {
            // only after a press: the console can eat it
            if (pushed) {
                v = cvar.Cvar_VariableString(Cmd_Argv(2));
                pushed = false;
            }
        },
        else => Com_Printf("Cmd_PVstr_f: unexpected leading character '%c'\n", @as(c_int, Cmd_Argv(0)[0])),
    }
    if (v != null) Cbuf_InsertText(va("%s\n", v));
}

/// vstr <cvar>: runs a cvar's text
export fn Cmd_Vstr_f() callconv(.c) void {
    if (Cmd_Argc() != 2) {
        Com_Printf("vstr <variablename> : execute a variable command\n");
        return;
    }
    Cbuf_InsertText(va("%s\n", cvar.Cvar_VariableString(Cmd_Argv(1))));
}

export fn Cmd_Echo_f() callconv(.c) void {
    var i: c_int = 1;
    while (i < Cmd_Argc()) : (i += 1) Com_Printf("%s ", Cmd_Argv(i));
    Com_Printf("\n");
}

// ---- the tokens of the command line -------------------------------------
const CmdFunction = extern struct {
    next: ?*CmdFunction,
    name: [*c]u8,
    function: c.xcommand_t,
};

var cmd_argc: usize = 0;
var cmd_argv: [c.MAX_STRING_TOKENS][*c]u8 = undefined; // into cmd_tokenized
var cmd_tokenized: [c.BIG_INFO_STRING + c.MAX_STRING_TOKENS]u8 = undefined; // the tokens, each with its 0
var cmd_cmd: [c.BIG_INFO_STRING]u8 = @splat(0); // the line as it came, cut to fit
var cmd_functions: ?*CmdFunction = null;

pub export fn Cmd_Argc() c_int {
    return cast(c_int, cmd_argc);
}

pub export fn Cmd_Argv(arg: c_int) [*c]u8 {
    if (cmd_argc <= @as(c_uint, @bitCast(arg))) return @constCast("");
    return cmd_argv[cast(usize, arg)];
}

/// For the VMs, which can't be given a pointer
export fn Cmd_ArgvBuffer(arg: c_int, buffer: [*c]u8, bufferLength: c_int) void {
    c.Q_strncpyz(buffer, Cmd_Argv(arg), bufferLength);
}

var cmd_args: [c.MAX_STRING_CHARS]u8 = undefined;

/// Every argument from the first, with a space between each two (cut to fit)
export fn Cmd_Args() [*c]u8 {
    cmd_args[0] = 0;
    join(&cmd_args, 1);
    return &cmd_args;
}

var cmd_args_from: [c.BIG_INFO_STRING]u8 = undefined;

/// Every argument from arg, with a space between each two (cut to fit)
export fn Cmd_ArgsFrom(arg: c_int) [*c]u8 {
    cmd_args_from[0] = 0;
    join(&cmd_args_from, cast(usize, @max(arg, 0)));
    return &cmd_args_from;
}

fn join(buf: []u8, from: usize) void {
    var i = from;
    while (i < cmd_argc) : (i += 1) {
        c.Q_strcat(buf.ptr, cast(c_int, buf.len), cmd_argv[i]);
        if (i != cmd_argc - 1) c.Q_strcat(buf.ptr, cast(c_int, buf.len), " ");
    }
}

var cmd_args_raw: [c.BIG_INFO_STRING]u8 = undefined;

/// The line as it came from argument arg on: its quotes and spacing kept
export fn Cmd_ArgsFromRaw(arg_in: c_int) [*c]u8 {
    cmd_args_raw[0] = 0;
    const arg: usize = cast(usize, @max(arg_in, 0));
    var argc: usize = 0;
    var t: [*]const u8 = &cmd_cmd;
    while (true) {
        // past spaces and comments
        while (true) {
            while (t[0] != 0 and isSpace(t[0])) t += 1;
            if (t[0] == 0) return &cmd_args_raw;
            if (t[0] == '/' and t[1] == '/') return &cmd_args_raw;
            if (t[0] == '/' and t[1] == '*') {
                while (t[0] != 0 and (t[0] != '*' or t[1] != '/')) t += 1;
                if (t[0] == 0) return &cmd_args_raw;
                t += 2;
            } else break;
        }
        if (argc == arg) break;

        if (t[0] == '"') {
            argc += 1;
            t += 1;
            while (t[0] != 0 and t[0] != '"') t += 1;
            if (t[0] == 0) return &cmd_args_raw;
            t += 1;
            continue;
        }

        argc += 1;
        while (!isSpace(t[0])) {
            if (t[0] == '"') break;
            if (t[0] == '/' and (t[1] == '/' or t[1] == '*')) break;
            t += 1;
        }
        if (t[0] == 0) return &cmd_args_raw;
    }
    c.Q_strncpyz(&cmd_args_raw, t, cmd_args_raw.len);
    return &cmd_args_raw;
}

export fn Cmd_ArgsBuffer(buffer: [*c]u8, bufferLength: c_int) void {
    c.Q_strncpyz(buffer, Cmd_Args(), bufferLength);
}

/// The line as it came (for rcon, to pass on its quoting)
export fn Cmd_Cmd() [*c]u8 {
    return &cmd_cmd;
}

/// Newlines in the arguments become spaces, for VMs that would run them
export fn Cmd_Args_Sanitize() void {
    var i: usize = 1;
    while (i < cmd_argc) : (i += 1) {
        var p = cmd_argv[i];
        while (p[0] != 0) : (p += 1) {
            if (p[0] == '\n' or p[0] == '\r') p[0] = ' ';
        }
    }
}

/// The line into tokens: words, "quoted strings" (without \" escapes), up
/// to a // comment, past /* */ ones; at most MAX_STRING_TOKENS of them
fn tokenize(text_in: [*c]const u8, ignore_quotes: bool) void {
    cmd_argc = 0;
    if (text_in == null) return;
    c.Q_strncpyz(&cmd_cmd, text_in, cmd_cmd.len);

    var t: [*]const u8 = &cmd_cmd; // the copy, which is cut to fit
    var out: usize = 0;
    while (true) {
        if (cmd_argc == c.MAX_STRING_TOKENS) return; // usually something malicious

        while (true) {
            while (t[0] != 0 and isSpace(t[0])) t += 1;
            if (t[0] == 0) return;
            if (t[0] == '/' and t[1] == '/') return;
            if (t[0] == '/' and t[1] == '*') {
                while (t[0] != 0 and (t[0] != '*' or t[1] != '/')) t += 1;
                if (t[0] == 0) return;
                t += 2;
            } else break;
        }

        cmd_argv[cmd_argc] = &cmd_tokenized[out];
        cmd_argc += 1;
        if (!ignore_quotes and t[0] == '"') {
            t += 1;
            while (t[0] != 0 and t[0] != '"') : (t += 1) {
                cmd_tokenized[out] = t[0];
                out += 1;
            }
            cmd_tokenized[out] = 0;
            out += 1;
            if (t[0] == 0) return;
            t += 1;
            continue;
        }

        // to a space, a quote or a comment
        while (!isSpace(t[0])) : (t += 1) {
            if (!ignore_quotes and t[0] == '"') break;
            if (t[0] == '/' and (t[1] == '/' or t[1] == '*')) break;
            cmd_tokenized[out] = t[0];
            out += 1;
        }
        cmd_tokenized[out] = 0;
        out += 1;
        if (t[0] == 0) return;
    }
}

export fn Cmd_TokenizeString(text_in: [*c]const u8) void {
    tokenize(text_in, false);
}

export fn Cmd_TokenizeStringIgnoreQuotes(text_in: [*c]const u8) void {
    tokenize(text_in, true);
}

// ---- the commands --------------------------------------------------------

/// A command and what runs it; without a function, it's one only for
/// completion, which the game modules run
pub export fn Cmd_AddCommand(cmd_name: [*c]const u8, function: c.xcommand_t) void {
    var cmd = cmd_functions;
    while (cmd) |f| : (cmd = f.next) {
        if (c.strcmp(cmd_name, f.name) == 0) {
            // completion-only commands can be added twice without a word
            if (function != null) Com_Printf("Cmd_AddCommand: %s already defined\n", cmd_name);
            return;
        }
    }
    // a small block, so the zone doesn't fragment
    const f: *CmdFunction = @ptrCast(@alignCast(c.S_Malloc(@sizeOf(CmdFunction))));
    f.name = c.CopyString(cmd_name);
    f.function = function;
    f.next = cmd_functions;
    cmd_functions = f;
}

export fn Cmd_RemoveCommand(cmd_name: [*c]const u8) void {
    var back: *?*CmdFunction = &cmd_functions;
    while (back.*) |f| : (back = &f.next) {
        if (c.strcmp(cmd_name, f.name) == 0) {
            back.* = f.next;
            if (f.name != null) c.Z_Free(f.name);
            c.Z_Free(f);
            return;
        }
    }
}

export fn Cmd_CommandCompletion(callback: ?*const fn ([*c]const u8) callconv(.c) void) void {
    var cmd = cmd_functions;
    while (cmd) |f| : (cmd = f.next) callback.?(f.name);
}

/// Runs a whole line: a command, else a cvar, else the client's game, the
/// server's game or the UI, else it goes to the server (as chat, mostly)
export fn Cmd_ExecuteString(text: [*c]const u8) void {
    Cmd_TokenizeString(text);
    if (Cmd_Argc() == 0) return;

    var prev: *?*CmdFunction = &cmd_functions;
    while (prev.*) |f| : (prev = &f.next) {
        if (c.Q_stricmp(cmd_argv[0], f.name) == 0) {
            // to the front, where it is found sooner next time
            prev.* = f.next;
            f.next = cmd_functions;
            cmd_functions = f;
            const function = f.function orelse break; // the game modules' to run
            function();
            return;
        }
    }

    if (cvar.Cvar_Command() != 0) return;
    if (running(c.com_cl_running) and c.CL_GameCommand() != 0) return;
    if (running(c.com_sv_running) and c.SV_GameCommand() != 0) return;
    if (running(c.com_cl_running) and c.UI_GameCommand() != 0) return;
    c.CL_ForwardCommandToServer(text);
}

fn running(v: [*c]c.cvar_t) bool {
    return v != null and v.*.integer != 0;
}

/// cmdlist [filter]
export fn Cmd_List_f() callconv(.c) void {
    const match: [*c]u8 = if (1 < Cmd_Argc()) Cmd_Argv(1) else null;
    var i: c_int = 0;
    var cmd = cmd_functions;
    while (cmd) |f| : (cmd = f.next) {
        if (match != null and c.Com_Filter(match, f.name, c.qfalse) == 0) continue;
        Com_Printf("%s\n", f.name);
        i += 1;
    }
    Com_Printf("%i commands\n", i);
}

export fn Cmd_Init() void {
    Cmd_AddCommand("cmdlist", &Cmd_List_f);
    Cmd_AddCommand("exec", &Cmd_Exec_f);
    Cmd_AddCommand("vstr", &Cmd_Vstr_f);
    Cmd_AddCommand("+vstr", &Cmd_PVstr_f);
    Cmd_AddCommand("-vstr", &Cmd_PVstr_f);
    Cmd_AddCommand("echo", &Cmd_Echo_f);
    Cmd_AddCommand("wait", &Cmd_Wait_f);
}

// ---- for the test --------------------------------------------------------
comptime {
    if (builtin.is_test) {
        @export(&testState, .{ .name = "cmd_zig_state" });
        @export(&testReset, .{ .name = "cmd_zig_reset" });
    }
}
fn testReset() callconv(.c) void {
    cmd_functions = null;
    cmd_argc = 0;
    cmd_cmd[0] = 0;
    cmd_wait = 0;
    cmd_max = 0;
    cmd_size = 0;
    // not pushed: the C's is static in its function, and goes on from one
    // scenario to the next the same way
}
fn testState(data: *[*]u8, size: *c_int, max: *c_int, wait: *c_int, pushed_: *c_int) callconv(.c) void {
    data.* = &cmd_text_buf;
    size.* = cast(c_int, cmd_size);
    max.* = cast(c_int, cmd_max);
    wait.* = cmd_wait;
    pushed_.* = @intFromBool(pushed);
}
