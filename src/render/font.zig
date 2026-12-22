//! Fonts drawn before the game was made: for each size a file of where each
//! character is in which picture (fonts/fontImage_<size>.dat).  Replaces
//! code/renderer/tr_font.c, which stays in the tree as the reference of
//! font_test.zig (test/r_font_ref.c).  Without the part that made those files
//! with FreeType, which wasn't compiled in.
const std = @import("std");
const c = @import("renderer_c");

const Font = c.fontInfo_t;
/// (one for each size, whatever its font is called)
const max_fonts = 6;
var fonts: [max_fonts]Font = undefined;
var count: usize = 0;

comptime {
    // Its words are little-endian, as here: a file is a fontInfo_t
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
    std.debug.assert(@sizeOf(Font) == 256 * 80 + 4 + 64);
}

/// The renderer starts
pub export fn R_InitFreeType() void {
    count = 0;
}

/// and ends: the handles of its shaders with it
pub export fn R_DoneFreeType() void {
    count = 0;
}

fn say(what: [*:0]const u8) void {
    c.ri.Printf.?(c.PRINT_ALL, "RE_RegisterFont: %s\n", what);
}

/// The font of a size, whatever its name.  Without one, out stays as it was.
/// (A QVM's out can be anywhere, aligned or not.)
pub export fn RE_RegisterFont(font_name: ?[*:0]const u8, point_size: c_int, out: ?*align(1) Font) void {
    if (font_name == null) return say("called with empty name");
    const to = out orelse return; // (the C wrote to it)

    // make sure the render thread is stopped
    c.R_SyncRenderThread();

    var buffer: [c.MAX_QPATH]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&buffer, "fonts/fontImage_{d}.dat", .{if (point_size <= 0) 12 else point_size}, 0) catch unreachable;

    // (the C looked at how many there are first, and with six had none of
    // them for who asked again)
    for (fonts[0..count]) |*f| if (c.Q_stricmp(name, &f.name) == 0) {
        to.* = f.*;
        return;
    };
    if (count == max_fonts) return say("Too many fonts registered already.");

    const f = &fonts[count];
    if (!load(name, f)) return say("FreeType code not available");
    for (&f.glyphs) |*g| {
        g.shaderName[g.shaderName.len - 1] = 0;
        g.glyph = c.RE_RegisterShaderNoMip(&g.shaderName);
    }
    c.Q_strncpyz(&f.name, name, f.name.len);
    count += 1;
    to.* = f.*;
}

fn load(name: [*:0]const u8, f: *Font) bool {
    if (c.ri.FS_ReadFile.?(name, null) != @sizeOf(Font)) return false;
    var file: ?*anyopaque = null;
    const len = c.ri.FS_ReadFile.?(name, &file);
    const bytes: [*]const u8 = @ptrCast(file orelse return false);
    defer c.ri.FS_FreeFile.?(file); // (the C kept it)
    if (len != @sizeOf(Font)) return false;
    @memcpy(std.mem.asBytes(f), bytes[0..@sizeOf(Font)]);
    return true;
}
