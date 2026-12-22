//! Completing a console line with Tab, in Zig (port of the Field_ functions in
//! code/qcommon/common.c): commands, cvars, and after some commands what they
//! take, as maps, configs, demos and keys.
//!
//! The same as the C, which src/qcommon/common_test.zig compares against,
//! with these bugs fixed the same way:
//!  - The match was put into the line as if all of the line's buffer were
//!    still to come, and what is left is filled with zeros: as many bytes
//!    past the line as there are in front of the word were cleared, at every
//!    Tab, and a long match was written there.
//!  - An empty line was looked at in front of its start.
//!  - A match that filled the line left the cursor past its end.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");
const common = @import("common.zig");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;

/// What is being completed, and what is known of the matches so far
var typed: [*:0]const u8 = "";
var shortest: [c.MAX_TOKEN_CHARS]u8 = undefined;
var matches: c_int = 0;
var field: *c.field_t = undefined;

const Callback = fn ([*c]const u8) callconv(.c) void;

export fn Field_Clear(edit: *c.field_t) void {
    @memset(&edit.buffer, 0);
    edit.cursor = 0;
    edit.scroll = 0;
}

fn begins(s: [*c]const u8, with: [*:0]const u8) bool {
    return c.Q_stricmpn(s, with, cast(c_int, std.mem.len(with))) == 0;
}

/// Counts a match, and cuts the shortest to what they have in common
fn findMatches(s: [*c]const u8) callconv(.c) void {
    if (!begins(s, typed)) return;
    matches += 1;
    if (matches == 1) {
        c.Q_strncpyz(&shortest, s, shortest.len);
        return;
    }
    var i: usize = 0;
    while (shortest[i] != 0) : (i += 1) {
        if (s[i] == 0 or std.ascii.toLower(shortest[i]) != std.ascii.toLower(s[i])) {
            shortest[i] = 0;
            return;
        }
    }
}

fn match() [*:0]const u8 {
    return @ptrCast(&shortest);
}

fn printMatches(s: [*c]const u8) callconv(.c) void {
    if (begins(s, match())) Com_Printf("    %s\n", s);
}

fn printCvarMatches(s: [*c]const u8) callconv(.c) void {
    if (!begins(s, match())) return;
    var value: [c.TRUNCATE_LENGTH]u8 = undefined;
    c.Com_TruncateLongString(&value, c.Cvar_VariableString(s));
    Com_Printf("    %s = \"%s\"\n", s, &value);
}

fn lineLength() usize {
    return std.mem.indexOfScalar(u8, &field.buffer, 0).?;
}

/// Puts the match in place of what was typed; whether there are more to show
fn putMatch() bool {
    if (matches == 0) return false;
    const offset = lineLength() - std.mem.len(typed);
    c.Q_strncpyz(field.buffer[offset..].ptr, &shortest, cast(c_int, field.buffer.len - offset));
    if (matches == 1) c.Q_strcat(&field.buffer, field.buffer.len, " ");
    field.cursor = cast(c_int, lineLength());
    if (matches == 1) return false;
    Com_Printf("]%s\n", &field.buffer);
    return true;
}

fn begin() void {
    matches = 0;
    shortest[0] = 0;
}

fn completeKey() void {
    begin();
    c.Key_KeynameCompletion(&findMatches);
    if (putMatch()) c.Key_KeynameCompletion(&printMatches);
}

fn completeFile(dir: [*:0]const u8, ext: [*:0]const u8, strip_ext: bool) void {
    begin();
    c.FS_FilenameCompletion(dir, ext, @intFromBool(strip_ext), &findMatches);
    if (putMatch()) c.FS_FilenameCompletion(dir, ext, @intFromBool(strip_ext), &printMatches);
}

fn completeName(commands: bool, cvars: bool) void {
    if (typed[0] == '\\' or typed[0] == '/') typed += 1;
    begin();
    if (typed[0] == 0) return;
    if (commands) c.Cmd_CommandCompletion(&findMatches);
    if (cvars) c.Cvar_CommandCompletion(&findMatches);
    if (!putMatch()) return;
    if (commands) c.Cmd_CommandCompletion(&printMatches);
    if (cvars) c.Cvar_CommandCompletion(&printCvarMatches);
}

/// A line typed in the game starts with a \, or it is said aloud.  False if
/// there is no room for it.
fn addSlash() bool {
    const line = &field.buffer;
    if (line[0] == 0 or line[0] == '\\') return true;
    if (line[0] != '/') {
        const len = lineLength();
        if (line.len <= len + 1) return false;
        std.mem.copyBackwards(u8, line[1 .. len + 2], line[0 .. len + 1]);
        field.cursor += 1;
    }
    line[0] = '\\';
    return true;
}

fn isOne(name: [*c]const u8, of: []const [*:0]const u8) bool {
    for (of) |s| if (c.Q_stricmp(name, s) == 0) return true;
    return false;
}

fn completeCommand(line: [*c]u8, commands: bool, cvars: bool) void {
    const cmd = c.Com_SkipCharset(line, @constCast(" \""));
    c.Cmd_TokenizeStringIgnoreQuotes(cmd);
    var argument = c.Cmd_Argc();
    // a space at the end: the next one, of which nothing is there yet
    const len = std.mem.len(@as([*:0]u8, @ptrCast(cmd)));
    if (len != 0 and cmd[len - 1] == ' ') {
        typed = "";
        argument += 1;
    } else {
        typed = @ptrCast(c.Cmd_Argv(argument - 1));
    }

    if (!common.dedicatedBuild() and !addSlash()) return;
    if (argument <= 1) return completeName(commands, cvars);

    var name = c.Cmd_Argv(0);
    if (!common.dedicatedBuild() and (name[0] == '\\' or name[0] == '/')) name += 1;

    if (c.strchr(cmd, ';')) |p| return completeCommand(p + 1, true, true);

    // (what a command takes should be known by the command)
    if (argument == 2 and isOne(name, &.{ "map", "devmap", "spmap", "spdevmap" })) {
        completeFile("maps", "bsp", true);
    } else if (argument == 2 and isOne(name, &.{ "exec", "writeconfig" })) {
        completeFile("", "cfg", false);
    } else if (argument == 2 and isOne(name, &.{"condump"})) {
        completeFile("", "txt", false);
    } else if (argument == 2 and isOne(name, &.{ "toggle", "vstr", "set", "seta", "setu", "sets" })) {
        if (after(cmd, 1)) |p| completeCommand(p, false, true);
    } else if (common.dedicatedBuild()) {
        return;
    } else if (argument == 2 and isOne(name, &.{"demo"})) {
        completeFile("demos", ".urtdemo", true);
    } else if (argument == 2 and isOne(name, &.{"rcon"})) {
        if (after(cmd, 1)) |p| completeCommand(p, true, true);
    } else if (isOne(name, &.{"bind"})) {
        if (argument == 2) {
            if (after(cmd, 1) != null) completeKey();
        } else if (after(cmd, 2)) |p| {
            completeCommand(p, true, true);
        }
    }
}

/// The line after its first words, if there is more of it
fn after(cmd: [*c]u8, words: c_int) ?[*c]u8 {
    const p = c.Com_SkipTokens(cmd, words, @constCast(" "));
    return if (@intFromPtr(cmd) < @intFromPtr(p)) p else null;
}

export fn Field_AutoComplete(edit: *c.field_t) void {
    field = edit;
    completeCommand(&edit.buffer, true, true);
}
