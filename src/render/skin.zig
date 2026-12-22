//! Skins: which shader each surface of a player's model has.  Replaces
//! code/renderer/tr_skin.c, which stays in the tree as the reference of
//! skin_test.zig (test/r_skin_ref.c).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");

// ---- the skin files' words -------------------------------------------------

/// Words as the C's: a byte from 0x80 up is a space (its chars are signed),
/// a comma ends one, and one too long is empty (a quoted one is cut).
const Words = struct {
    text: []const u8,
    at: usize = 0,
    word: [c.MAX_TOKEN_CHARS:0]u8 = undefined,

    fn isSpace(ch: u8) bool {
        return ch <= ' ' or 0x80 <= ch;
    }

    fn rest(w: *const Words) []const u8 {
        return w.text[w.at..];
    }

    fn skipTo(w: *Words, what: []const u8, past: usize) void {
        w.at = if (std.mem.find(u8, w.rest(), what)) |n| w.at + n + past else w.text.len;
    }

    fn skipSpace(w: *Words) void {
        while (w.at < w.text.len) {
            if (isSpace(w.text[w.at])) {
                w.at += 1;
            } else if (std.mem.startsWith(u8, w.rest(), "//")) {
                w.skipTo("\n", 0);
            } else if (std.mem.startsWith(u8, w.rest(), "/*")) {
                w.skipTo("*/", 2);
            } else return;
        }
    }

    fn next(w: *Words) [:0]const u8 {
        w.skipSpace();
        const left = w.rest();
        if (left.len == 0) return "";
        var from: []const u8 = undefined;
        if (left[0] == '"') {
            const end = std.mem.findScalar(u8, left[1..], '"');
            from = left[1..][0 .. end orelse left.len - 1];
            w.at += 1 + from.len + @intFromBool(end != null);
            from = from[0..@min(from.len, c.MAX_TOKEN_CHARS - 1)];
        } else {
            // (the first is of the word, a comma too)
            var n: usize = 1;
            while (n < left.len and !isSpace(left[n]) and left[n] != ',') n += 1;
            w.at += n;
            from = if (n < c.MAX_TOKEN_CHARS) left[0..n] else "";
        }
        @memcpy(w.word[0..from.len], from);
        w.word[from.len] = 0;
        return w.word[0..from.len :0];
    }
};

// ---- skins -----------------------------------------------------------------

fn new(comptime T: type) *T {
    return @ptrCast(@alignCast(c.ri.Hunk_Alloc.?(@sizeOf(T), c.h_low).?));
}

/// One more surface, with no name
fn addSurface(skin: *c.skin_t) *c.skinSurface_t {
    const surf = new(c.skinSurface_t);
    skin.surfaces[cast(usize, skin.numSurfaces)] = surf;
    skin.numSurfaces += 1;
    return surf;
}

pub export fn RE_RegisterSkin(name_ptr: ?[*:0]const u8) c.qhandle_t {
    const name = std.mem.span(name_ptr orelse "");
    if (name.len == 0) {
        c.Com_Printf("Empty name passed to RE_RegisterSkin\n");
        return 0;
    }
    if (c.MAX_QPATH <= name.len) {
        c.Com_Printf("Skin name exceeds MAX_QPATH\n");
        return 0;
    }

    // see if the skin is already loaded (one without surfaces is the default)
    const tr = &c.tr;
    const count = cast(usize, tr.numSkins);
    for (1..@max(count, 1)) |i| {
        const skin = tr.skins[i];
        if (c.Q_stricmp(&skin.*.name, name) == 0) return if (skin.*.numSurfaces == 0) 0 else cast(c_int, i);
    }
    if (count == c.MAX_SKINS) {
        c.ri.Printf.?(c.PRINT_WARNING, "WARNING: RE_RegisterSkin( '%s' ) MAX_SKINS hit\n", name.ptr);
        return 0;
    }
    const skin = new(c.skin_t);
    tr.skins[count] = skin;
    tr.numSkins += 1;
    c.Q_strncpyz(&skin.name, name, skin.name.len);
    skin.numSurfaces = 0;

    // make sure the render thread is stopped
    c.R_SyncRenderThread();

    // If not a .skin file, load as a single shader
    if (!std.mem.endsWith(u8, name, ".skin")) {
        addSurface(skin).shader = c.R_FindShader(name, c.LIGHTMAP_NONE, c.qtrue);
        return cast(c_int, count);
    }

    var file: ?*anyopaque = null;
    _ = c.ri.FS_ReadFile.?(name, &file);
    const text: [*:0]const u8 = @ptrCast(file orelse return 0);
    readSurfaces(skin, name, std.mem.span(text));
    c.ri.FS_FreeFile.?(file);
    return if (skin.numSurfaces == 0) 0 else cast(c_int, count);
}

fn readSurfaces(skin: *c.skin_t, name: [:0]const u8, text: []const u8) void {
    var words: Words = .{ .text = text };
    while (true) {
        const surface = words.next();
        if (surface.len == 0) return;
        // in lower case, so that comparing is faster
        var surface_name: [c.MAX_QPATH]u8 = undefined;
        c.Q_strncpyz(&surface_name, surface, surface_name.len);
        _ = c.Q_strlwr(&surface_name);
        const is_tag = std.mem.find(u8, surface, "tag_") != null;
        if (std.mem.startsWith(u8, words.rest(), ",")) words.at += 1;
        if (is_tag) continue;

        const shader = words.next();
        if (c.MD3_MAX_SURFACES <= skin.numSurfaces) {
            c.ri.Printf.?(c.PRINT_WARNING, "WARNING: Ignoring surfaces in '%s', the max is %d surfaces!\n", name.ptr, @as(c_int, c.MD3_MAX_SURFACES));
            return;
        }
        const surf = addSurface(skin);
        c.Q_strncpyz(&surf.name, &surface_name, surf.name.len);
        surf.shader = c.R_FindShader(shader, c.LIGHTMAP_NONE, c.qtrue);
    }
}

/// The default skin, with the default shader
pub export fn R_InitSkins() void {
    const skin = new(c.skin_t);
    c.tr.skins[0] = skin;
    c.tr.numSkins = 1;
    c.Q_strncpyz(&skin.name, "<default skin>", skin.name.len);
    skin.numSurfaces = 0;
    addSurface(skin).shader = c.tr.defaultShader;
}

pub export fn R_GetSkinByHandle(skin: c.qhandle_t) *c.skin_t {
    return c.tr.skins[if (skin < 1 or c.tr.numSkins <= skin) 0 else cast(usize, skin)];
}

/// The command skinlist
pub export fn R_SkinList_f() void {
    const print = c.ri.Printf.?;
    print(c.PRINT_ALL, "------------------\n");
    for (c.tr.skins[0..cast(usize, c.tr.numSkins)], 0..) |skin, i| {
        print(c.PRINT_ALL, "%3i:%s\n", cast(c_int, i), &skin.*.name);
        for (skin.*.surfaces[0..cast(usize, skin.*.numSurfaces)]) |surf| {
            print(c.PRINT_ALL, "       %s = %s\n", &surf.*.name, &surf.*.shader.*.name);
        }
    }
    print(c.PRINT_ALL, "------------------\n");
}
