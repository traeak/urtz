//! Skins (code/renderer/tr_skin.c) through test/r_skin_ref.c: skin files
//! parse into the right surfaces, and nothing is written or read past what
//! was allocated or read. BSP_CORPUS=dir also loads every .skin of
//! dir/*.pk3 and checks it against a plain reading of the file.
const std = @import("std");
const cast = @import("cast").cast;
const testing = std.testing;
const pk3 = @import("pk3");

extern fn s_reset() void;
extern fn s_file(name: [*:0]const u8, data: [*]const u8, len: c_int) void;
extern fn s_register(name: [*:0]const u8) c_int;
extern fn s_num_skins() c_int;
extern fn s_files_out() c_int;
extern fn s_guards_ok() c_int;
extern fn s_log() [*:0]const u8;
extern fn s_dump(h: c_int) [*:0]const u8;

const gpa = testing.allocator;

fn file(name: [:0]const u8, data: []const u8) void {
    s_file(name.ptr, data.ptr, cast(c_int, data.len));
}

fn dump(h: c_int) []const u8 {
    return std.mem.span(s_dump(h));
}

fn logHas(s: []const u8) bool {
    return std.mem.indexOf(u8, std.mem.span(s_log()), s) != null;
}

test "a skin file's surfaces, lowercased, without tags" {
    s_reset();
    file("models/p/head.skin", "H_Head,models/p/head\r\nu_torso,models/p/torso\ntag_weapon,\n\nl_legs,\"models/p/legs\"\n");
    const h = s_register("models/p/head.skin");
    try testing.expect(0 < h);
    try testing.expectEqualStrings(
        \\models/p/head.skin 3
        \\h_head models/p/head
        \\u_torso models/p/torso
        \\l_legs models/p/legs
        \\
    , dump(h));
    // Again, under another spelling: the same skin, the file not read again.
    try testing.expectEqual(h, s_register("MODELS/P/HEAD.SKIN"));
    try testing.expectEqual(@as(c_int, 2), s_num_skins());
    try testing.expectEqual(@as(c_int, 0), s_files_out());
    try testing.expect(s_guards_ok() != 0);
}

test "the default skin and skins with no surfaces" {
    s_reset();
    // R_InitSkins gave the default skin's surface a pointer's size.
    try testing.expect(s_guards_ok() != 0);
    try testing.expectEqualStrings("<default skin> 1\n <default>\n", dump(0));
    try testing.expectEqual(@as(c_int, 0), s_register("missing.skin"));
    file("empty.skin", "tag_x,\n// nothing\n");
    try testing.expectEqual(@as(c_int, 0), s_register("empty.skin"));
    try testing.expectEqual(@as(c_int, 0), s_register("empty.skin"));
    try testing.expectEqual(@as(c_int, 0), s_register(""));
    try testing.expectEqual(@as(c_int, 0), s_files_out());
    try testing.expect(s_guards_ok() != 0);
}

test "a shader's name as a skin: one surface" {
    s_reset();
    // RE_RegisterSkin gave the surface a pointer's size, and compared names
    // shorter than ".skin" from before their start.
    for ([_][:0]const u8{ "models/p/flat", "ab", "skin", ".skin.tga" }) |name| {
        const h = s_register(name.ptr);
        try testing.expect(0 < h);
        var want: [128]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{s} 1\n {s}\n", .{ name, name }), dump(h));
    }
    try testing.expect(s_guards_ok() != 0);
}

test "surfaces past what skin_t holds are left out, with a warning" {
    s_reset();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..40) |i| try text.print(gpa, "s{d},models/p/s{d}\n", .{ i, i });
    file("many.skin", text.items);
    const h = s_register("many.skin");
    try testing.expect(0 < h);
    const d = dump(h);
    try testing.expect(std.mem.startsWith(u8, d, "many.skin 32\ns0 models/p/s0\n"));
    try testing.expect(std.mem.endsWith(u8, d, "s31 models/p/s31\n"));
    try testing.expect(logHas("WARNING: Ignoring surfaces in 'many.skin', the max is 32 surfaces!"));
    try testing.expectEqual(@as(c_int, 0), s_files_out());
    try testing.expect(s_guards_ok() != 0);
}

test "a quote left open ends at the end of the file" {
    s_reset();
    // The parser went past the file's 0 and read on.
    file("open.skin", "h_head,\"models/p/head");
    const h = s_register("open.skin");
    try testing.expectEqualStrings("open.skin 1\nh_head models/p/head\n", dump(h));
    // A quoted shader name as long as a token can be: cut, not written
    // past the token.
    s_reset();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, "h_head,\"");
    try text.appendNTimes(gpa, 'x', 1100);
    try text.appendSlice(gpa, "\"\nu_torso,models/p/torso\n");
    file("long.skin", text.items);
    const h2 = s_register("long.skin");
    const d = dump(h2);
    try testing.expect(std.mem.startsWith(u8, d, "long.skin 2\nh_head xxxx"));
    try testing.expect(std.mem.endsWith(u8, d, "u_torso models/p/torso\n"));
    try testing.expect(s_guards_ok() != 0);
}

// ---- the game's skins -------------------------------------------------------

fn readEntry(arc: *pk3.Archive, i: usize, size: usize) ![]u8 {
    const data = try gpa.alloc(u8, size);
    errdefer gpa.free(data);
    const f = try pk3.openFile(arc, i);
    defer pk3.closeFile(f);
    var got: usize = 0;
    while (got < data.len) {
        const n = try f.read(data[got..]);
        if (n == 0) break;
        got += n;
    }
    if (got != data.len) return error.ShortRead;
    return data;
}

/// The skin as a plain reading of its lines gives it: "name,shader", the
/// name lowercased, tags, comments and blank lines left out.
fn plainReading(gpa_: std.mem.Allocator, name: []const u8, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa_);
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa_);
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "//")) continue;
        const comma = std.mem.indexOfScalar(u8, trimmed, ',') orelse trimmed.len;
        const surf = std.mem.trim(u8, trimmed[0..comma], " \t");
        if (std.mem.indexOf(u8, surf, "tag_") != null) continue;
        const shader = if (comma < trimmed.len) std.mem.trim(u8, trimmed[comma + 1 ..], " \t") else "";
        for (surf) |c| try lines.append(gpa_, std.ascii.toLower(c));
        try lines.print(gpa_, " {s}\n", .{shader});
        n += 1;
    }
    try out.print(gpa_, "{s} {d}\n{s}", .{ name, n, lines.items });
    return out.toOwnedSlice(gpa_);
}

test "corpus (BSP_CORPUS=dir of pk3s): every skin as its lines read" {
    const dir_path = std.c.getenv("BSP_CORPUS") orelse return error.SkipZigTest;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);

    var names: std.ArrayList([:0]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var texts: std.ArrayList([]u8) = .empty;
    defer {
        for (texts.items) |t| gpa.free(t);
        texts.deinit(gpa);
    }
    var it = dir.iterate();
    var path: [4096]u8 = undefined;
    while (try it.next(io)) |ent| {
        if (!std.ascii.endsWithIgnoreCase(ent.name, ".pk3")) continue;
        const full = try std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir_path, ent.name }, 0);
        const arc = pk3.open(full) orelse return error.BadPk3;
        defer pk3.close(arc);
        for (arc.entries, 0..) |entry, i| {
            if (!std.ascii.endsWithIgnoreCase(entry.name, ".skin")) continue;
            try texts.append(gpa, try readEntry(arc, i, entry.uncompressed));
            try names.append(gpa, try gpa.dupeSentinel(u8, entry.name, 0));
        }
    }
    // Each on its own (there are more than MAX_SKINS).
    var loaded: usize = 0;
    for (names.items, texts.items) |name, text| {
        s_reset();
        file(name, text);
        const h = s_register(name.ptr);
        errdefer std.debug.print("{s}\n{s}\n", .{ name, s_log() });
        const want = try plainReading(gpa, name, text);
        defer gpa.free(want);
        if (std.mem.endsWith(u8, std.mem.sliceTo(want, '\n'), " 0")) {
            // no surfaces: the default skin
            try testing.expectEqual(@as(c_int, 0), h);
        } else {
            try testing.expect(0 < h);
            loaded += 1;
            try testing.expectEqualStrings(want, dump(h));
        }
        try testing.expect(!logHas("WARNING"));
        try testing.expect(s_guards_ok() != 0);
        try testing.expectEqual(@as(c_int, 0), s_files_out());
    }
    std.debug.print("corpus: {d} skins, {d} loaded\n", .{ names.items.len, loaded });
    try testing.expect(400 < loaded);
}
