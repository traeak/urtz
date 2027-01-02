//! Changes the game's System menus (ui/system.menu and ui/ingame_system.menu of
//! Urban Terror 4.3) as they are read.  Their "Graphics" page offers "Color
//! Depth:", "Texture Quality:" (its bits) and "Compress Textures:", something
//! only OpenGL did: those go, and what is below moves up.  Two new pages have
//! this renderer's settings: "Quality", how clean the picture is, and
//! "Effects", what is added to it.  "Quality" is where the page "Special FX"
//! was, which the menus still have as a comment, and still hide by its name,
//! "bumpy"; the buttons below it move down for "Effects".
//! On their "Sound" page "dmaHD Enabled:", which is always on, makes way for
//! "Headphones:", and "Quality:" offers 44 kHz too.
//! The sensitivity slider of the controls menus (ui/controls.menu and
//! ui/ingame_controls.menu) went from 1 to 30, with what players use in its
//! first bit: it goes from 0.5 to 10. They say again that they wait for a key
//! once a line has been clicked: the game's code can, but the menus had it as a
//! comment. Without it one clicks again, which makes that the mouse button's,
//! and there is none left to fire with. In ui/controls.menu a line's words can
//! be clicked too, not just what is right of them.
//! The gun's page of the options menus (ui/options.menu and
//! ui/ingame_options.menu) gets this renderer's "Gun Size:", below the game's
//! "Smaller Gun:". Their general settings get the hints (src/client/hints.zig), and
//! the meters the graphs (src/client/graph.zig).

const std = @import("std");
const cast = @import("cast").cast;
const Allocator = std.mem.Allocator;
const List = std.ArrayListUnmanaged(u8);

const gone = [_][]const u8{ "\"Color Depth:\"", "\"Texture Quality:\"", "\"Compress Textures:\"" };
const row_height = 20;
const button_height = 24;

/// `low`: what the preset "Low" makes of it (preset.zig), if it does
const Setting = struct { label: []const u8, cvar: [:0]const u8, list: []const u8, low: ?[:0]const u8 = null };
/// The page "Quality"
pub const quality = [_]Setting{
    .{ .label = "Preset:", .cvar = "r_preset", .list = "\"My Own\" 0 \"Low\" 1" },
    .{ .label = "Anti-aliasing:", .cvar = "r_ext_multisample", .list = "\"Off\" 0 \"2x\" 2 \"4x\" 4 \"8x\" 8", .low = "0" },
    .{ .label = "3D Resolution:", .cvar = "r_supersample", .list = "\"50%\" 0.5 \"67%\" 0.67 \"75%\" 0.75 \"100%\" 1 \"150%\" 1.5 \"200%\" 2", .low = "1" },
    .{ .label = "Edge Smoothing:", .cvar = "r_edgeAA", .list = "\"Off\" 0 \"FXAA\" 1 \"SMAA\" 2", .low = "0" },
    .{ .label = "Sharpening:", .cvar = "r_sharpen", .list = "\"Off\" 0 \"Low\" 0.35 \"Mid\" 0.65 \"High\" 1", .low = "0" },
    .{ .label = "Anisotropic Filter:", .cvar = "r_ext_texture_filter_anisotropic", .list = "\"Off\" 0 \"On\" 1 \"2x\" 2 \"4x\" 4 \"8x\" 8 \"16x\" 16", .low = "0" },
    .{ .label = "Distant Textures:", .cvar = "r_simpleMipMaps", .list = "\"Sharp\" 1 \"Smooth\" 0" },
    .{ .label = "Curve Detail:", .cvar = "r_curveDetail", .list = "\"Normal\" 1 \"Fine\" 2 \"Finest\" 4", .low = "1" },
    .{ .label = "Player Models:", .cvar = "r_smoothModels", .list = "\"Normal\" 0 \"Rounder\" 1", .low = "0" },
    .{ .label = "Contrast:", .cvar = "r_contrast", .list = "\"Low\" 0.75 \"Normal\" 1 \"High\" 1.25 \"Highest\" 1.5", .low = "1" },
    .{ .label = "Colors:", .cvar = "r_saturation", .list = "\"Pale\" 0.75 \"Normal\" 1 \"Rich\" 1.25 \"Vivid\" 1.5", .low = "1" },
    .{ .label = "Fast Brightness:", .cvar = "r_fastGamma", .list = "\"Off\" 0 \"On\" 1", .low = "1" },
} ++ if (@import("builtin").os.tag == .linux) [_]Setting{
    // (src/platform/card_clock.zig)
    .{ .label = "Faster Response:", .cvar = "r_fasterResponse", .list = "\"Off\" 0 \"On\" 1" },
} else [_]Setting{};

/// The page "Effects"
pub const effects = [_]Setting{
    .{ .label = "Bloom:", .cvar = "r_bloom", .list = "\"Off\" 0 \"Low\" 1 \"Mid\" 2 \"High\" 4", .low = "0" },
    .{ .label = "Sun Shafts:", .cvar = "r_sunShafts", .list = "\"Off\" 0 \"Low\" 0.5 \"Mid\" 1 \"High\" 2", .low = "0" },
    .{ .label = "Ambient Occlusion:", .cvar = "r_ssao", .list = "\"Off\" 0 \"Low\" 0.5 \"Mid\" 1 \"High\" 1.5", .low = "0" },
    .{ .label = "Soft Smoke:", .cvar = "r_softSmoke", .list = "\"Off\" 0 \"On\" 1", .low = "0" },
    .{ .label = "Plant Sway:", .cvar = "r_plantSway", .list = "\"Off\" 0 \"Light\" 1 \"Strong\" 2", .low = "0" },
    .{ .label = "Player Shadows:", .cvar = "r_playerShadows", .list = "\"Off\" 0 \"Light\" 0.5 \"Dark\" 1", .low = "0" },
    .{ .label = "Reflections:", .cvar = "r_shine", .list = "\"Off\" 0 \"Low\" 0.5 \"Mid\" 1 \"High\" 1.5", .low = "0" },
    .{ .label = "Dynamic Lights:", .cvar = "r_dlightMode", .list = "\"Simple\" 0 \"Per-pixel\" 1" },
    .{ .label = "Surface Relief:", .cvar = "r_relief", .list = "\"Off\" 0 \"Low\" 0.5 \"Mid\" 1 \"High\" 1.5", .low = "0" },
    .{ .label = "Close-up Detail:", .cvar = "r_textureDetail", .list = "\"Off\" 0 \"Low\" 0.5 \"Mid\" 1 \"High\" 2", .low = "0" },
};

/// What differs between the two menus
const Menu = struct {
    name: []const u8,
    /// where the settings are: left, the first's top, width
    row: [3]u32,
    text_align: [2]u32,
    /// the page's button, and "Apply" where that is part of a page
    buttons: []const u8,
    /// a button that doesn't hide "bumpy"
    forgets: ?[2][]const u8,
    /// the buttons below "Quality": before their y, the y's, after it
    lower: struct { []const u8, [3]u32, []const u8 },
};

const menus = [_]Menu{
    .{
        .name = "name \"system_menu\"",
        .row = .{ 150, 40, 200 },
        .text_align = .{ 40, 20 },
        .buttons = button("ctr_quality", "visible 1", "Quality", 68, "hide graphics ; hide sound ; hide network ; hide effects ; show bumpy", "ctr_quality") ++
            button("bumpy", "visible 0", "Apply", 169, "open vid_restart_popmenu", "bumpy") ++
            button("ctr_effects", "visible 1", "Effects", 92, "hide graphics ; hide sound ; hide network ; hide bumpy ; show effects", "ctr_effects") ++
            button("effects", "visible 0", "Apply", 169, "open vid_restart_popmenu", "effects"),
        .forgets = .{ "hide graphics ; hide sound ; show network }", "hide graphics ; hide sound ; hide bumpy ; show network }" },
        .lower = .{ "rect 366 ", .{ 145, 116, 92 }, " 80 24" },
    },
    .{
        .name = "name \"ingame_system\"",
        .row = .{ 30, 60, 259 },
        .text_align = .{ 140, 15 },
        .buttons = ingameButton("quality_button", "Quality", 69, "hide effects ; show bumpy") ++
            ingameButton("effects_button", "Effects", 93, "hide bumpy ; show effects"),
        .forgets = null,
        .lower = .{ "rect 296 ", .{ 161, 118, 93 }, " 68 24" },
    },
};

/// A button of ingame_system.menu
fn ingameButton(comptime name: []const u8, comptime text: []const u8, comptime y: u32, comptime action: []const u8) []const u8 {
    return "itemDef {\n\tname " ++ name ++ "\n\ttype 1\n\tstyle 1\n\t" ++ std.fmt.comptimePrint("rect 296 {d} 68 24", .{y}) ++
        "\n\tforecolor 1 1 1 1\n\tbackcolor 0 0 0 0\n\tvisible 1\n\ttext \"" ++ text ++ "\"\n\ttextalignx 8\n\ttextaligny 18\n\ttextscale .25" ++
        "\n\taction { play \"sound/misc/kcaction.wav\" ; hide sound ; hide network ; hide graphics ; " ++ action ++ " }" ++
        "\n\tmouseEnter { setitemcolor " ++ name ++ " backcolor 0 0 .55 1 }\n\tmouseExit { setitemcolor " ++ name ++ " backcolor 0 0 0 0 }\n}\n";
}

/// A button of system.menu: what is clicked, and its text
fn button(comptime name: []const u8, comptime visible: []const u8, comptime text: []const u8, comptime y: u32, comptime action: []const u8, comptime lit: []const u8) []const u8 {
    const rect = std.fmt.comptimePrint("rect 366 {d} 80 24", .{y});
    return "itemDef {\n\tname " ++ name ++ "\n\ttype 1\n\tgroup grpSystembutton\n\tstyle 1\n\t" ++ rect ++
        "\n\tforecolor 1 1 1 1\n\tbackcolor 0 0 0 0\n\t" ++ visible ++
        "\n\taction { play \"sound/misc/kcaction.wav\" ; " ++ action ++ " }" ++
        "\n\tmouseEnter { setitemcolor " ++ lit ++ " backcolor 0 0 .55 1 }\n\tmouseExit { setitemcolor " ++ lit ++ " backcolor 0 0 0 0 }\n}\n" ++
        "itemDef {\n\tname " ++ name ++ "\n\ttext \"" ++ text ++ "\"\n\ttype 0\n\ttextscale .25\n\tgroup grpSystembutton\n\tstyle 1\n\t" ++ rect ++
        "\n\ttextalignx 10\n\ttextaligny 18\n\tforecolor 1 1 1 1\n\tbackcolor 0 0 0 0\n\t" ++ visible ++ "\n\tdecoration\n}\n";
}

/// An item of a page's settings
const Item = struct {
    from: usize,
    to: usize,
    /// its rect's first number, its second, and where that is
    x: u32,
    y: u32,
    y_from: usize,
    y_to: usize,

    /// The next at or after `start` that has `mark`
    fn next(text: []const u8, start: usize, mark: []const u8) ?Item {
        var at = start;
        while (std.mem.findPos(u8, text, at, "itemDef")) |from| {
            const to = end(text, from) orelse return null;
            at = to;
            const item = text[from..to];
            if (std.mem.find(u8, item, mark) == null) continue;
            var i = from + (std.mem.find(u8, item, "rect ") orelse continue) + "rect ".len;
            const x = number(text, &i) orelse continue;
            if (290 <= x) continue; // a button
            while (text[i] == ' ') i += 1;
            const y_from = i;
            const y = number(text, &i) orelse continue;
            return .{ .from = from, .to = to, .x = x, .y = y, .y_from = y_from, .y_to = i };
        }
        return null;
    }

    /// After the item's closing brace
    fn end(text: []const u8, from: usize) ?usize {
        var depth: usize = 0;
        for (text[from..], from..) |ch, i| {
            if (ch == '{') depth += 1;
            if (ch != '}') continue;
            if (depth <= 1) return if (depth == 1) i + 1 else null;
            depth -= 1;
        }
        return null;
    }

    fn number(text: []const u8, i: *usize) ?u32 {
        const from = i.*;
        while (i.* < text.len and std.ascii.isDigit(text[i.*])) i.* += 1;
        return std.fmt.parseInt(u32, text[from..i.*], 10) catch null;
    }

    fn isGone(item: Item, text: []const u8) bool {
        for (gone) |label| if (std.mem.find(u8, text[item.from..item.to], label) != null) return true;
        return false;
    }
};

/// Of the page "Sound"
const sound_changes = [_][2][]const u8{
    .{ "text \"dmaHD Enabled:\"", "text \"Headphones:\"" },
    .{ "cvar \"dmaHD_enable\"", "cvar \"s_headphones\"" },
    .{ "\"22 (High)\" 22 }", "\"22 (High)\" 22 \"44 (Best)\" 44 }" },
};

/// The slider's default, least and most
const old_slider = "cvarfloat \"sensitivity\" 5 1 30";
const new_slider = "cvarfloat \"sensitivity\" 5 0.5 10";

/// What the game says of the line the mouse is on (which shows and hides this):
/// that it can be clicked, or that it waits for a key
const key_status =
    \\itemDef {{
    \\    name keyBindStatus
    \\    rect {d} {d} {d} 15
    \\    ownerdraw UI_KEYBINDSTATUS
    \\    text " "
    \\    forecolor 1 .75 0 1
    \\    textscale .2
    \\    textalign ITEM_ALIGN_CENTER
    \\    textalignx {d}
    \\    textaligny 12
    \\    visible 0
    \\    decoration
    \\}}
    \\
;
const Status = struct { menu: []const u8, x: u32, y: u32, w: u32 };
const statuses = [_]Status{
    .{ .menu = "\"control_menu\"", .x = 10, .y = 282, .w = 354 },
    .{ .menu = "\"ingame_controls\"", .x = 20, .y = 257, .w = 335 },
};

/// The controls menu with the finer slider and what it says of its keys, which
/// is above the window, so after it
fn changeControls(a: Allocator, text: []const u8) !?[]u8 {
    const finer = try std.mem.replaceOwned(u8, a, text, old_slider, new_slider);
    const s = for (statuses) |s| {
        if (std.mem.find(u8, text, s.menu) != null) break s;
    } else return finer;
    const bind = std.mem.find(u8, finer, "ITEM_TYPE_BIND") orelse return finer;
    const at = std.mem.findLast(u8, finer[0..bind], "itemDef") orelse return finer;
    defer a.free(finer);
    var out: List = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, finer[0..at]);
    try out.print(a, key_status, .{ s.x, s.y, s.w, s.w / 2 });
    // (each of these lines: where it is, then where in it the words end)
    var from = at;
    while (std.mem.findPos(u8, finer, from, "ITEM_TYPE_BIND")) |line| {
        const end = std.mem.findPos(u8, finer, line, "itemDef") orelse finer.len;
        const rect = std.mem.find(u8, finer[line..end], narrow[0]) orelse break;
        const size = std.mem.find(u8, finer[line + rect .. end], narrow[1]) orelse break;
        const words = std.mem.find(u8, finer[line + rect + size .. end], narrow[2]) orelse break;
        const y = line + rect + narrow[0].len;
        try out.appendSlice(a, finer[from .. line + rect]);
        try out.appendSlice(a, wide[0]);
        try out.appendSlice(a, finer[y .. line + rect + size]);
        try out.appendSlice(a, wide[1]);
        try out.appendSlice(a, finer[line + rect + size + narrow[1].len .. line + rect + size + words]);
        try out.appendSlice(a, wide[2]);
        from = line + rect + size + words + narrow[2].len;
    }
    try out.appendSlice(a, finer[from..]);
    return try out.toOwnedSlice(a);
}

/// A line of ui/controls.menu begins 83 further left, and what is in it stays
const narrow = [_][]const u8{ "rect 99 ", " 256 20", "textalignx 40" };
const wide = [_][]const u8{ "rect 16 ", " 339 20", "textalignx 123" };

const small_gun = "cvar \"cg_gunSize\"";
const gun_size =
    \\itemDef {{
    \\    cvartest cg_drawhands
    \\    hideCvar {{ "0" }}
    \\    name gunscale
    \\    group gun
    \\    type ITEM_TYPE_MULTI
    \\    action {{ play "sound/misc/kcaction.wav" }}
    \\    text "Gun Size:"
    \\    cvar "r_gunScale"
    \\    cvarFloatList {{ "Normal" 1 "85%" 0.85 "70%" 0.7 "55%" 0.55 "40%" 0.4 }}
    \\    rect {d} {d} 250 20
    \\    textalign 0
    \\    textalignx 10
    \\    textaligny 15
    \\    textscale .25
    \\    forecolor 1 1 1 1
    \\    visible 1
    \\}}
    \\
;

/// "Gun Size:" below "Smaller Gun:", and what was there a row lower
fn addGunSize(a: Allocator, text: []const u8) !?[]u8 {
    var out: List = .empty;
    defer out.deinit(a);
    var below: ?u32 = null;
    var at: usize = 0;
    while (Item.next(text, at, "group gun")) |item| : (at = item.to) {
        const y = item.y + if (if (below) |b| b < item.y else false) @as(u32, row_height) else 0;
        try out.appendSlice(a, text[at..item.y_from]);
        try out.print(a, "{d}", .{y});
        try out.appendSlice(a, text[item.y_to..item.to]);
        if (std.mem.find(u8, text[item.from..item.to], small_gun) == null) continue;
        below = item.y;
        try out.append(a, '\n');
        try out.print(a, gun_size, .{ item.x, item.y + row_height });
    }
    if (below == null) return null;
    try out.appendSlice(a, text[at..]);
    return try out.toOwnedSlice(a);
}

const last_general = "cvar \"cl_autodownload\"";
const last_meter = "cvar \"cg_drawfps\"";
const added_row =
    \\itemDef {{
    \\    name {s}
    \\    group {s}
    \\    type ITEM_TYPE_MULTI
    \\    action {{ play "sound/misc/kcaction.wav" }}
    \\    text "{s}"
    \\    cvar "{s}"
    \\    cvarfloatlist {{ {s} }}
    \\    rect {d} {d} 250 20
    \\    textalign 0
    \\    textalignx 10
    \\    textaligny 15
    \\    textscale .25
    \\    forecolor 1 1 1 1
    \\    visible 1
    \\}}
    \\
;

/// Rows that a page of the options menus gets below the one with `after`
const Added = struct { after: []const u8, group: []const u8, rows: []const [3][]const u8 };
const added = [_]Added{
    .{ .after = last_general, .group = "general", .rows = &.{
        .{ "Damage Direction:", "cl_damageHint", "\"Off\" 0 \"Arc\" 1 \"Wide Arc\" 4 \"Edge Flash\" 2 \"Edge Arrow\" 3" },
        .{ "Sound Direction:", "cl_soundHint", "\"Off\" 0 \"Enemies\" 1 \"Everyone\" 2" },
    } },
    .{ .after = last_meter, .group = "meters", .rows = &.{
        .{ "Graphs:", "cl_graph", "\"Off\" 0 \"Frame Times\" 1 \"Connection\" 2 \"Both\" 3" },
        .{ "Speed Graph:", "cl_graphSpeed", "\"Off\" 0 \"On\" 1" },
        .{ "Graphs Position:", "cl_graphCorner", "\"Top Left\" 0 \"Right\" 1 \"Bottom Left\" 2 \"Bottom Right\" 3" },
        .{ "Graphs Size:", "cl_graphSize", "\"Small\" 1 \"Medium\" 2 \"Large\" 3" },
    } },
};

/// Those of one page (the text as it is if that row isn't there)
fn addRows(a: Allocator, text: []u8, page: Added) ![]u8 {
    errdefer a.free(text);
    const item = Item.next(text, 0, page.after) orelse return text;
    var out: List = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, text[0..item.to]);
    try out.append(a, '\n');
    for (page.rows, 1..) |row, i|
        try out.print(a, added_row, .{ row[1], page.group, row[0], row[1], row[2], item.x, item.y + cast(u32, i) * row_height });
    try out.appendSlice(a, text[item.to..]);
    const changed = try out.toOwnedSlice(a);
    a.free(text);
    return changed;
}

/// The menu changed (of allocator a); null if it isn't as in Urban Terror 4.3,
/// or without memory
pub fn change(a: Allocator, text: []const u8) ?[]u8 {
    if (std.mem.count(u8, text, old_slider) == 1) return changeControls(a, text) catch null;
    if (std.mem.count(u8, text, small_gun) == 1) {
        const with_size = (addGunSize(a, text) catch null) orelse return null;
        var changed = with_size;
        for (added) |page| changed = addRows(a, changed, page) catch return null;
        return changed;
    }
    const menu = for (&menus) |*m| {
        if (std.mem.find(u8, text, m.name) != null) break m;
    } else return null;

    // what goes: all three, or this is another menu
    var free_rows: [gone.len]u32 = undefined;
    var n: usize = 0;
    var at: usize = 0;
    while (Item.next(text, at, "name graphics")) |item| : (at = item.to) {
        if (!item.isGone(text)) continue;
        if (n == gone.len) return null;
        free_rows[n] = item.y;
        n += 1;
    }
    if (n != gone.len) return null;

    var out: List = .empty;
    defer out.deinit(a);
    const page = std.mem.find(u8, text, "//GRAPHICS") orelse return null;
    if (menu.forgets) |f| {
        const old = std.mem.find(u8, text[0..page], f[0]) orelse return null;
        out.appendSlice(a, text[0..old]) catch return null;
        out.appendSlice(a, f[1]) catch return null;
        out.appendSlice(a, text[old + f[0].len .. page]) catch return null;
    } else out.appendSlice(a, text[0..page]) catch return null;
    makeRoom(a, &out, menu) catch return null;
    out.appendSlice(a, menu.buttons) catch return null;
    addPage(a, &out, menu, "bumpy", &quality) catch return null;
    addPage(a, &out, menu, "effects", &effects) catch return null;

    at = page;
    while (Item.next(text, at, "name graphics")) |item| : (at = item.to) {
        out.appendSlice(a, text[at..item.from]) catch return null;
        if (item.isGone(text)) continue;
        var up: u32 = 0;
        for (free_rows) |y| {
            if (y < item.y) up += row_height;
        }
        out.appendSlice(a, text[item.from..item.y_from]) catch return null;
        out.print(a, "{d}", .{item.y - up}) catch return null;
        out.appendSlice(a, text[item.y_to..item.to]) catch return null;
    }
    out.appendSlice(a, text[at..]) catch return null;
    for (sound_changes) |change_| {
        const from = std.mem.find(u8, out.items, change_[0]) orelse continue;
        out.replaceRange(a, from, change_[0].len, change_[1]) catch return null;
    }
    return out.toOwnedSlice(a) catch null;
}

fn replaceAll(a: Allocator, out: *List, old: []const u8, new: []const u8) !void {
    const changed = try std.mem.replaceOwned(u8, a, out.items, old, new);
    out.deinit(a);
    out.* = .fromOwnedSlice(changed);
}

/// The game's buttons below "Quality" a row lower, and hiding "Effects" too
fn makeRoom(a: Allocator, out: *List, menu: *const Menu) !void {
    var old: [32]u8 = undefined;
    var new: [32]u8 = undefined;
    // (the lowest first: one's new place is near another's old)
    for (menu.lower[1]) |y| try replaceAll(a, out, //
        std.fmt.bufPrint(&old, "{s}{d}{s}", .{ menu.lower[0], y, menu.lower[2] }) catch unreachable, //
        std.fmt.bufPrint(&new, "{s}{d}{s}", .{ menu.lower[0], y + button_height, menu.lower[2] }) catch unreachable);
    try replaceAll(a, out, "hide bumpy", "hide bumpy ; hide effects");
}

fn addPage(a: Allocator, out: *List, menu: *const Menu, name: []const u8, settings: []const Setting) !void {
    for (settings, 0..) |s, i| {
        try out.print(a,
            \\itemDef {{
            \\    name {s}
            \\    group grpSystem
            \\    type ITEM_TYPE_MULTI
            \\    text "{s}"
            \\    cvar "{s}"
            \\    cvarFloatList {{ {s} }}
            \\    rect {d} {d} {d} 18
            \\    textalign ITEM_ALIGN_RIGHT
            \\    textalignx {d}
            \\    textaligny {d}
            \\    textscale .25
            \\    forecolor 1 1 1 1
            \\    visible 0
            \\    action {{ play "sound/misc/kcaction.wav" }}
            \\}}
            \\
        , .{ name, s.label, s.cvar, s.list, menu.row[0], menu.row[1] + cast(u32, i) * row_height, menu.row[2], menu.text_align[0], menu.text_align[1] });
    }
}

// ---- tests -----------------------------------------------------------------

const testing = std.testing;

fn testItem(comptime label: []const u8, comptime y: []const u8) []const u8 {
    return "itemDef {\n name graphics\n text \"" ++ label ++ "\"\n cvarFloatList { \"a\" 0 }\n rect 30 " ++ y ++ " 259 20\n action { play \"x\" }\n}\n";
}

const test_menu = "{ menuDef {\n name \"ingame_system\"\n" ++
    "itemDef {\n name graphics_button\n rect 296 45 68 24\n}\n//GRAPHICS\n" ++
    testItem("Video Mode:", "80") ++ testItem("Color Depth:", "100") ++ testItem("Fullscreen:", "120") ++
    testItem("Texture Quality:", "160") ++ testItem("Compress Textures:", "200") ++ testItem("Brightness:", "300") ++ "//SOUND\n} }\n";

test "what does nothing goes, and what is below it moves up" {
    const new = change(testing.allocator, test_menu) orelse return error.NotChanged;
    defer testing.allocator.free(new);
    for (gone) |label| try testing.expect(std.mem.find(u8, new, label) == null);
    try testing.expect(std.mem.find(u8, new, testItem("Video Mode:", "80")) != null);
    try testing.expect(std.mem.find(u8, new, testItem("Fullscreen:", "100")) != null);
    try testing.expect(std.mem.endsWith(u8, new, comptime (testItem("Brightness:", "240") ++ "//SOUND\n} }\n")));
    try testing.expect(std.mem.find(u8, new, "rect 296 45 68 24") != null); // the page's button stays
    for (quality ++ effects) |s| {
        const at = std.mem.find(u8, new, s.label) orelse return error.Missing;
        try testing.expect(at < std.mem.find(u8, new, "Video Mode:").?);
    }
    try testing.expectEqual(std.mem.count(u8, new, "{"), std.mem.count(u8, new, "}"));
}

test "no button is on another, whichever page is shown" {
    for (menus) |menu| {
        var ys: [16]u32 = undefined;
        var count: usize = 0;
        for (menu.lower[1]) |y| {
            ys[count] = y + button_height;
            count += 1;
        }
        var rest = menu.buttons;
        while (std.mem.find(u8, rest, menu.lower[0])) |i| : (count += 1) {
            rest = rest[i + menu.lower[0].len ..];
            ys[count] = try std.fmt.parseInt(u32, rest[0..std.mem.findScalar(u8, rest, ' ').?], 10);
        }
        try testing.expect(5 <= count);
        // each page's "Apply" is in the same place, and one of them is shown
        for (ys[0..count]) |a| for (ys[0..count]) |b| try testing.expect(a == b or button_height <= @max(a, b) - @min(a, b));
    }
}

test "the pages hide each other, and each button is there once" {
    const buttons = "onOpen { show graphics ; hide bumpy}\nrect 296 45 68 24\naction { show sound ; hide bumpy}\nrect 296 93 68 24\nrect 296 118 68 24\nrect 296 161 68 24\n";
    const menu = try std.mem.replaceOwned(u8, testing.allocator, test_menu, "//GRAPHICS\n", buttons ++ "//GRAPHICS\n");
    defer testing.allocator.free(menu);
    const new = change(testing.allocator, menu) orelse return error.NotChanged;
    defer testing.allocator.free(new);
    try testing.expect(std.mem.find(u8, new, "onOpen { show graphics ; hide bumpy ; hide effects}") != null);
    try testing.expect(std.mem.find(u8, new, "show sound ; hide bumpy ; hide effects}") != null);
    try testing.expect(std.mem.find(u8, new, "hide graphics ; hide effects ; show bumpy }") != null);
    try testing.expect(std.mem.find(u8, new, "hide graphics ; hide bumpy ; show effects }") != null);
    for ([_][]const u8{ "69", "93", "117", "142", "185" }) |y| {
        var rect: [24]u8 = undefined;
        try testing.expectEqual(1, std.mem.count(u8, new, try std.fmt.bufPrint(&rect, "rect 296 {s} 68 24", .{y})));
    }
}

test "the sound page has headphones" {
    const old = "//SOUND\ncvarfloatlist { \"11 (Low)\" 11 \"22 (High)\" 22 }\ntext \"dmaHD Enabled:\"\ncvar \"dmaHD_enable\"\ncvartest \"dmaHD_enable\"\n";
    const menu = try std.mem.replaceOwned(u8, testing.allocator, test_menu, "//SOUND\n", old);
    defer testing.allocator.free(menu);
    const new = change(testing.allocator, menu) orelse return error.NotChanged;
    defer testing.allocator.free(new);
    try testing.expect(std.mem.endsWith(u8, new, "22 \"44 (Best)\" 44 }\ntext \"Headphones:\"\ncvar \"s_headphones\"\ncvartest \"dmaHD_enable\"\n} }\n"));
}

test "the sensitivity slider is finer" {
    const new = change(testing.allocator, "itemDef {\r\n\tcvarfloat \"sensitivity\" 5 1 30\r\n\trect 1 2 3 4\r\n}") orelse return error.NotChanged;
    defer testing.allocator.free(new);
    try testing.expectEqualStrings("itemDef {\r\n\tcvarfloat \"sensitivity\" 5 0.5 10\r\n\trect 1 2 3 4\r\n}", new);
    try testing.expect(change(testing.allocator, "cvarfloat \"sensitivity\" 5 1 20") == null);
}

test "the controls say when they wait for a key" {
    const line = "itemDef {\r\n\ttype ITEM_TYPE_BIND\r\n\tmouseenter { show keyBindStatus }\r\n}\r\n";
    const window = "itemDef {\r\n\tname window\r\n}\r\n";
    const slider = "itemDef {\r\n\t" ++ old_slider ++ "\r\n}\r\n";
    inline for (statuses) |s| {
        const head = "{ menuDef {\r\n\tname " ++ s.menu ++ "\r\n" ++ window;
        const new = change(testing.allocator, head ++ line ++ line ++ slider ++ "} }") orelse return error.NotChanged;
        defer testing.allocator.free(new);
        try testing.expect(std.mem.startsWith(u8, new, head ++ "itemDef {\n    name keyBindStatus\n"));
        try testing.expect(std.mem.endsWith(u8, new, "    decoration\n}\n" ++ line ++ line ++ comptime (window[0..11] ++ "\t" ++ new_slider ++ "\r\n}\r\n} }")));
        try testing.expectEqual(1, std.mem.count(u8, new, "ownerdraw UI_KEYBINDSTATUS"));
        try testing.expectEqual(std.mem.count(u8, new, "{"), std.mem.count(u8, new, "}"));
    }
}

test "a line's words can be clicked, and it looks the same" {
    const head = "{ menuDef {\n name \"control_menu\"\n" ++ old_slider ++ "\n";
    const bind = "itemDef {{\n type ITEM_TYPE_BIND\n rect {s} {d} {d} 20\n textalignx {d}\n}}\n";
    const other = "itemDef {\n type ITEM_TYPE_YESNO\n rect 99 40 256 20\n textalignx 40\n}\n";
    const f = std.fmt.comptimePrint;
    const new = change(testing.allocator, head ++ comptime (f(bind, .{ "99", 20, 256, 40 }) ++ other ++ f(bind, .{ "99", 60, 256, 40 })) ++ "} }") orelse return error.NotChanged;
    defer testing.allocator.free(new);
    try testing.expect(std.mem.endsWith(u8, new, comptime (f(bind, .{ "16", 20, 339, 123 }) ++ other ++ f(bind, .{ "16", 60, 339, 123 })) ++ "} }"));
    // the in-game menu's have other numbers
    const same = change(testing.allocator, "\"ingame_controls\"\n" ++ old_slider ++ comptime f(bind, .{ "0", 180, 320, 187 })) orelse return error.NotChanged;
    defer testing.allocator.free(same);
    try testing.expect(std.mem.endsWith(u8, same, comptime f(bind, .{ "0", 180, 320, 187 })));
}

test "the gun's page has the size" {
    const row = "itemDef {{\r\n\tname a\r\n\tgroup {s}\r\n\t{s}\r\n\trect 185 {d} 250 20\r\n}}\r\n";
    const f = std.fmt.comptimePrint;
    const old = "{ " ++ comptime (f(row, .{ "chat", "x", 95 }) ++ f(row, .{ "gun", "cvar \"cg_drawhands\"", 35 }) ++ f(row, .{ "gun", small_gun, 55 }) ++ f(row, .{ "gun", "y", 75 }) ++ f(row, .{ "gun", "z", 175 })) ++ "//END }\n";
    const want = "{ " ++ comptime (f(row, .{ "chat", "x", 95 }) ++ f(row, .{ "gun", "cvar \"cg_drawhands\"", 35 }) ++ f(row, .{ "gun", small_gun, 55 })[0 .. f(row, .{ "gun", small_gun, 55 }).len - 2] ++
        "\n" ++ f(gun_size, .{ 185, 75 }) ++ "\r\n" ++ f(row, .{ "gun", "y", 95 }) ++ f(row, .{ "gun", "z", 195 })) ++ "//END }\n";
    const new = change(testing.allocator, old) orelse return error.NotChanged;
    defer testing.allocator.free(new);
    try testing.expectEqualStrings(want, new);
    try testing.expect(change(testing.allocator, small_gun) == null);
}

test "the meters have the graphs, last" {
    const gun = "itemDef {\n group gun\n " ++ small_gun ++ "\n rect 185 55 250 20\n}\n";
    const text = "{ itemDef {\n group meters\n " ++ last_meter ++ "\n rect 185 155 250 20\n}\n" ++ gun ++ "}\n";
    const got = change(testing.allocator, text).?;
    defer testing.allocator.free(got);
    try testing.expect(std.mem.find(u8, got, "group meters\n    type ITEM_TYPE_MULTI") != null);
    try testing.expect(std.mem.find(u8, got, "cvar \"cl_graph\"\n    cvarfloatlist { \"Off\" 0 \"Frame Times\" 1 \"Connection\" 2 \"Both\" 3 }\n    rect 185 175 250 20") != null);
    try testing.expect(std.mem.find(u8, got, "cvar \"cl_graphSpeed\"\n    cvarfloatlist { \"Off\" 0 \"On\" 1 }\n    rect 185 195 250 20") != null);
    try testing.expect(std.mem.find(u8, got, "cvar \"cl_graphCorner\"\n    cvarfloatlist { \"Top Left\" 0 \"Right\" 1 \"Bottom Left\" 2 \"Bottom Right\" 3 }\n    rect 185 215 250 20") != null);
    try testing.expect(std.mem.find(u8, got, "cvar \"cl_graphSize\"\n    cvarfloatlist { \"Small\" 1 \"Medium\" 2 \"Large\" 3 }\n    rect 185 235 250 20") != null);
    try testing.expect(std.mem.find(u8, got, "cl_damageHint") == null);
    try testing.expectEqual(std.mem.countScalar(u8, got, '{'), std.mem.countScalar(u8, got, '}'));
}

test "the general settings have the hints, last" {
    const gun = "itemDef {\n group gun\n " ++ small_gun ++ "\n rect 172 40 250 20\n}\n";
    const text = "{ itemDef {\n group general\n " ++ last_general ++ "\n rect 172 140 250 20\n}\n" ++ gun ++ "}\n";
    const got = change(testing.allocator, text).?;
    defer testing.allocator.free(got);
    try testing.expect(std.mem.find(u8, got, "cvar \"cl_damageHint\"\n    cvarfloatlist { \"Off\" 0 \"Arc\" 1 \"Wide Arc\" 4 \"Edge Flash\" 2 \"Edge Arrow\" 3 }\n    rect 172 160 250 20") != null);
    try testing.expect(std.mem.find(u8, got, "cvar \"cl_soundHint\"\n    cvarfloatlist { \"Off\" 0 \"Enemies\" 1 \"Everyone\" 2 }\n    rect 172 180 250 20") != null);
    try testing.expect(std.mem.find(u8, got, "r_gunScale") != null);
}

test "another menu stays as it is" {
    try testing.expect(change(testing.allocator, "") == null);
    try testing.expect(change(testing.allocator, "name \"ingame_system\"") == null);
    for ([_][]const u8{ "Color Depth:", "//GRAPHICS", "ingame_system" }) |part| {
        const other = try std.mem.replaceOwned(u8, testing.allocator, test_menu, part, "x");
        defer testing.allocator.free(other);
        try testing.expect(change(testing.allocator, other) == null);
    }
    // cut off anywhere
    for (0..std.mem.find(u8, test_menu, "Compress Textures:").?) |n| if (change(testing.allocator, test_menu[0..n])) |new| {
        testing.allocator.free(new);
        return error.Changed;
    };
}
