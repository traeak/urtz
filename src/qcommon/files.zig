//! The file system, in Zig (port of code/qcommon/files.c): a name is looked
//! for in a list of folders and of the pk3 files in them, the last added
//! first; what is written goes below fs_homepath.  A server that is pure says
//! which pk3 files count.  Reading pk3 files is src/fs/pk3.zig, FS_Printf
//! code/qcommon/fs_varargs.c.
//!
//! The same as the C, which src/qcommon/files_test.zig compares against, with
//! these bugs fixed the same way:
//!  - A server could have a client download files that aren't pk3s, such as a
//!    config: by an @ in a pk3's name, which ends a name in the list of
//!    downloads, or by a name so long that its end was cut off.
//!  - A folder opens like a file on Unix, with a length of -1: FS_ReadFile
//!    then wrote a byte before its buffer.  So did a journal with such a
//!    length.  What has no length that an int holds isn't found now.
//!  - The game's modules could give handles past the table, or not open, and
//!    lengths below 0.
//!  - A path past 255 characters to list went past a buffer on the stack; an
//!    empty one, and names shorter than an extension, were read before their
//!    beginning.
//!  - FS_Rename and FS_SV_Rename, when they had to copy, removed the file also
//!    when that failed (a download was gone then).
//!  - Files still open in pk3s when these are closed, as the menu's music is
//!    when a server is joined, went on reading from what had been freed.  They
//!    are closed first now, and the music is stopped.
//!  - With a fs_game that has no default.cfg, going back to the last one set a
//!    cvar that isn't there, and the game ended.
//!  - A mod with an empty description.txt took a handle each time mods were
//!    listed, and a file too big for the memory left its handle.
//!  - After a pure server, each restart had the next one wanted, without end
//!    where there was no default.cfg.
//!  - The number of files in pk3 files grew with each restart.
//!
//! Left as it is: the checksum that should tell a pure server of files read
//! from folders is 0 but once in 32768 times (random() is q_shared.h's, from 0
//! to 1), and players would be turned away if it did what it was meant to;
//! and FS_Seek from where a file is goes twice as far when a module opened it.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const c = @import("server_c");

extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;
extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_sprintf(dest: [*c]u8, size: c_int, fmt: [*:0]const u8, ...) void;
extern fn va(format: [*:0]const u8, ...) [*:0]u8;

// src/qcommon/common.zig
extern var com_fullyInitialized: c.qboolean;
extern fn Com_ReadCDKey(game: [*:0]const u8) void;
extern fn Com_AppendCDKey(game: [*:0]const u8) void;

// the C library's, as everything else that has files here uses it
const FILE = opaque {};
extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern fn fclose(f: *FILE) c_int;
extern fn fread(ptr: ?*anyopaque, size: usize, n: usize, f: *FILE) usize;
extern fn fwrite(ptr: ?*const anyopaque, size: usize, n: usize, f: *FILE) usize;
extern fn fseek(f: *FILE, offset: c_long, whence: c_int) c_int;
extern fn ftell(f: *FILE) c_long;
extern fn fflush(f: *FILE) c_int;
extern fn ferror(f: *FILE) c_int;
extern fn tmpfile() ?*FILE;
extern fn setvbuf(f: *FILE, buf: ?[*]u8, mode: c_int, size: usize) c_int;
extern fn remove(path: [*:0]const u8) c_int;
extern fn rename(from: [*:0]const u8, to: [*:0]const u8) c_int;
const SEEK_SET = 0;
const SEEK_CUR = 1;
const SEEK_END = 2;

// src/fs/pk3.zig
const Pk3 = opaque {};
const Pk3File = opaque {};
extern fn PK3_Open(path: [*:0]const u8) ?*Pk3;
extern fn PK3_Close(pk3: *Pk3) void;
extern fn PK3_NumFiles(pk3: *const Pk3) c_int;
extern fn PK3_FileName(pk3: *const Pk3, i: c_int) [*:0]const u8;
extern fn PK3_FileCRC(pk3: *const Pk3, i: c_int) c_uint;
extern fn PK3_FileSize(pk3: *const Pk3, i: c_int) c_uint;
extern fn PK3_OpenFile(pk3: *Pk3, i: c_int) ?*Pk3File;
extern fn PK3_Read(f: *Pk3File, buffer: ?*anyopaque, len: c_int) c_int;
extern fn PK3_Tell(f: *const Pk3File) c_long;
extern fn PK3_Rewind(f: *Pk3File) void;
extern fn PK3_CloseFile(f: *Pk3File) void;

const separator = if (builtin.os.tag == .windows) '\\' else '/';
const max_name = 256; // in a pk3, and of a handle
const max_paks = 4096; // that a server can name
const max_found = 0x1000; // files in a list, and its end
const no_files = "Filesystem call made without initialization\n";

/// A file in a pk3, by its name in lower case
const PakFile = extern struct { name: [*:0]u8, index: c_int, next: ?*PakFile };

const Pack = extern struct {
    filename: [c.MAX_OSPATH]u8, // c:\quake3\baseq3\pak0.pk3
    basename: [c.MAX_OSPATH]u8, // pak0
    gamename: [c.MAX_OSPATH]u8, // baseq3
    handle: *Pk3,
    checksum: c_int,
    pure_checksum: c_int, // with the server's feed in it
    num_files: c_int,
    referenced: c_int, // FS_*_REF
    hash_size: usize, // a power of 2
    files: [*]PakFile,

    /// Behind the pack, in the same block
    fn table(p: *Pack) []?*PakFile {
        const first: [*]?*PakFile = @ptrFromInt(@intFromPtr(p) + @sizeOf(Pack));
        return first[0..p.hash_size];
    }

    fn find(p: *Pack, name: [*:0]const u8) Found {
        return .{ .file = p.table()[hashOf(name, p.hash_size)], .name = name };
    }

    fn pure(p: *const Pack) bool {
        const sums = server_paks[0..num_server_paks];
        return sums.len == 0 or std.mem.findScalar(c_int, sums, p.checksum) != null;
    }
};

/// The files of a name in a pk3, the last first
const Found = struct {
    file: ?*PakFile,
    name: [*:0]const u8,

    fn next(f: *Found) ?*PakFile {
        while (f.file) |file| {
            f.file = file.next;
            if (order(file.name, f.name) == .eq) return file;
        }
        return null;
    }
};

const Directory = extern struct { path: [c.MAX_OSPATH]u8, game: [c.MAX_OSPATH]u8 };

/// Where to look: in a pk3 or a folder
const SearchPath = extern struct { next: ?*SearchPath, pack: ?*Pack, dir: ?*Directory };

/// Of the pk3 files in the search path
const Packs = struct {
    at: ?*SearchPath,

    fn next(p: *Packs) ?*Pack {
        while (p.at) |s| {
            p.at = s.next;
            if (s.pack) |pack| return pack;
        }
        return null;
    }
};

fn packs() Packs {
    return .{ .at = searchpaths };
}

const Handle = struct {
    file: ?*FILE = null,
    zip: ?*Pk3File = null, // one of the two, if it's open
    sync: bool = false, // flushed after each write
    size: c_int = 0, // FS_FOpenFileByMode's
    streamed: bool = false,
    name: [max_name]u8 = @splat(0),

    fn isOpen(h: *const Handle) bool {
        return h.file != null or h.zip != null;
    }
};

var handles: [c.MAX_FILE_HANDLES]Handle = @splat(.{}); // 0 is none

var gamedir: [c.MAX_OSPATH:0]u8 = @splat(0); // what is written goes there
var fs_debug: [*c]c.cvar_t = null;
var fs_homepath: [*c]c.cvar_t = null;
var fs_basepath: [*c]c.cvar_t = null;
var fs_basegame: [*c]c.cvar_t = null;
var fs_game: [*c]c.cvar_t = null;
var searchpaths: ?*SearchPath = null;
var load_stack: c_int = 0; // files in memory
var pack_files: c_int = 0; // in all pk3 files

var fake_checksum: c_int = 0;
var checksum_feed: c_int = 0;

/// The pk3s were put in the server's order
var reordered = false;

/// A pure server's: nothing is loaded from other pk3 files
var num_server_paks: usize = 0;
var server_paks: [max_paks]c_int = @splat(0);

/// Those the server uses, to know what to download
var num_referenced: usize = 0;
var referenced_paks: [max_paks]c_int = @splat(0);
var referenced_names: [max_paks]?[*:0]u8 = @splat(null);

/// The last that had a default.cfg
var last_base: [c.MAX_OSPATH:0]u8 = @splat(0);
var last_game: [c.MAX_OSPATH:0]u8 = @splat(0);

/// Better ones than in the pk3 files
const replacements = [_]struct { [*:0]const u8, []const u8 }{
    .{ "skull.tga", @embedFile("assets/skull.tga") },
    .{ "gfx/2d/bigchars.tga", @embedFile("assets/bigchars.tga") },
};

/// pak0.pk3's, of which a server without it makes the checksums too: its CRCs
/// with place for the feed in front, and the plain checksum
const pak0_headers = @embedFile("assets/pak0_headers.bin");
const pak0_checksum: c_int = @bitCast(@as(c_uint, 1566731103));
var pak0_pure_checksum: c_int = 0;

// ---- names -----------------------------------------------------------------

fn len(s: [*:0]const u8) usize {
    return std.mem.len(s);
}

fn same(a: [*c]const u8, b: [*c]const u8) bool {
    return c.Q_stricmp(a, b) == 0;
}

fn endsWith(s: [*:0]const u8, end: [:0]const u8) bool {
    const n = len(s);
    return end.len <= n and same(s + n - end.len, end);
}

fn endsWithAny(s: [*:0]const u8, ends: []const [:0]const u8) bool {
    for (ends) |e| {
        if (endsWith(s, e)) return true;
    }
    return false;
}

fn contains(s: [*:0]const u8, what: []const u8) bool {
    return std.mem.find(u8, std.mem.span(s), what) != null;
}

/// Names that go up, or to another drive
fn leaves(s: [*:0]const u8) bool {
    return contains(s, "..") or contains(s, "::");
}

/// A character of a path to compare: in any case, and with any separator
fn folded(ch: u8) i8 {
    return switch (ch) {
        '\\', ':' => '/',
        else => @bitCast(std.ascii.toUpper(ch)),
    };
}

fn order(a: [*:0]const u8, b: [*:0]const u8) std.math.Order {
    var i: usize = 0;
    while (true) : (i += 1) {
        const x = folded(a[i]);
        const y = folded(b[i]);
        if (x != y) return std.math.order(x, y);
        if (a[i] == 0) return .eq;
    }
}

export fn FS_FilenameCompare(s1: [*:0]const u8, s2: [*:0]const u8) c.qboolean {
    return @intFromBool(order(s1, s2) != .eq);
}

/// Without the extension
fn hashOf(name: [*:0]const u8, size: usize) usize {
    var hash: i64 = 0;
    var i: usize = 0;
    while (name[i] != 0 and name[i] != '.') : (i += 1) {
        const ch: i8 = @bitCast(if (name[i] == '\\') '/' else std.ascii.toLower(name[i]));
        hash +%= @as(i64, ch) *% cast(i64, i + 119);
    }
    hash ^= (hash >> 10) ^ (hash >> 20);
    return @as(usize, @truncate(@as(u64, @bitCast(hash)))) & (size - 1);
}

fn slashes(s: [*:0]u8) void {
    for (std.mem.span(s)) |*ch| {
        if (ch.* == '\\' or ch.* == ':') ch.* = '/';
    }
}

var ospaths: [2][c.MAX_OSPATH:0]u8 = undefined;
var ospath: u1 = 0;

/// base/game/name as the system wants it, good for two calls.  In the current
/// game's folder without a game.
export fn FS_BuildOSPath(base: [*c]const u8, game: [*c]const u8, qpath: [*c]const u8) [*:0]u8 {
    var temp: [c.MAX_OSPATH:0]u8 = undefined;
    ospath ^= 1;
    const to = &ospaths[ospath];
    const folder: [*c]const u8 = if (game == null or game[0] == 0) &gamedir else game;
    Com_sprintf(&temp, temp.len, "/%s/%s", folder, qpath);
    for (std.mem.sliceTo(&temp, 0)) |*ch| {
        if (ch.* == '/' or ch.* == '\\') ch.* = separator;
    }
    Com_sprintf(to, to.len, "%s%s", base, &temp);
    return to;
}

/// base/name, with the game's folder in the name
fn rootPath(base: [*c]const u8, name: [*c]const u8) [*:0]u8 {
    const path = FS_BuildOSPath(base, name, "");
    path[len(path) - 1] = 0; // the slash
    return path;
}

fn homePath(name: [*c]const u8) [*:0]u8 {
    return FS_BuildOSPath(fs_homepath.*.string, &gamedir, name);
}

// ---- the system's files ----------------------------------------------------

fn ready() void {
    if (searchpaths == null) Com_Error(c.ERR_FATAL, no_files);
}

fn debugging() bool {
    return fs_debug.*.integer != 0;
}

/// Null also for what opens, but has no length an int holds: a folder, or
/// 2 GB and more
fn openToRead(path: [*:0]const u8) ?*FILE {
    const f = fopen(path, "rb") orelse return null;
    if (fseek(f, 0, SEEK_END) == 0) {
        const n = ftell(f);
        if (0 <= n and n < std.math.maxInt(c_int) and fseek(f, 0, SEEK_SET) == 0) return f;
    }
    _ = fclose(f);
    return null;
}

/// The folders a file is to be in.  False if it would be outside.
fn createPath(path: [*:0]u8) bool {
    if (leaves(path)) {
        Com_Printf("WARNING: refusing to create relative path \"%s\"\n", path);
        return false;
    }
    var p = path + 1;
    while (p[0] != 0) : (p += 1) {
        if (p[0] != separator) continue;
        p[0] = 0;
        c.Sys_Mkdir(path);
        p[0] = separator;
    }
    return true;
}

var copy_buffer: [65536]u8 = undefined;

fn copyFile(from_path: [*:0]u8, to_path: [*:0]u8) bool {
    Com_Printf("copy %s to %s\n", from_path, to_path);
    if (contains(from_path, "journal.dat") or contains(from_path, "journaldata.dat")) {
        Com_Printf("Ignoring journal files\n");
        return false;
    }
    const from = openToRead(from_path) orelse return false;
    const to = (if (createPath(to_path)) fopen(to_path, "wb") else null) orelse {
        _ = fclose(from);
        return false;
    };
    var ok = true;
    while (ok) {
        const n = fread(&copy_buffer, 1, copy_buffer.len, from);
        if (n == 0) break;
        ok = fwrite(&copy_buffer, 1, n, to) == n;
    }
    if (ferror(from) != 0) ok = false;
    _ = fclose(from);
    if (fclose(to) != 0) ok = false;
    if (!ok) Com_Printf("couldn't copy %s\n", from_path);
    return ok;
}

fn moveFile(from: [*:0]u8, to: [*:0]u8) void {
    // else it may be on another disk
    if (rename(from, to) != 0 and copyFile(from, to)) _ = remove(from);
}

export fn FS_Remove(path: [*:0]const u8) void {
    _ = remove(path);
}

export fn FS_HomeRemove(path: [*:0]const u8) void {
    _ = remove(homePath(path));
}

fn exists(path: [*:0]const u8) c.qboolean {
    _ = fclose(fopen(path, "rb") orelse return c.qfalse);
    return c.qtrue;
}

/// In the current game's folder only, where a file is written
export fn FS_FileExists(name: [*:0]const u8) c.qboolean {
    return exists(homePath(name));
}

export fn FS_SV_FileExists(name: [*:0]const u8) c.qboolean {
    return exists(rootPath(fs_homepath.*.string, name));
}

export fn FS_SV_Rename(from: [*:0]const u8, to: [*:0]const u8) void {
    ready();
    c.S_ClearSoundBuffer(); // or it stutters
    const from_path = rootPath(fs_homepath.*.string, from);
    const to_path = rootPath(fs_homepath.*.string, to);
    if (debugging()) Com_Printf("FS_SV_Rename: %s --> %s\n", from_path, to_path);
    moveFile(from_path, to_path);
}

export fn FS_Rename(from: [*:0]const u8, to: [*:0]const u8) void {
    ready();
    c.S_ClearSoundBuffer();
    const from_path = homePath(from);
    const to_path = homePath(to);
    if (debugging()) Com_Printf("FS_Rename: %s --> %s\n", from_path, to_path);
    moveFile(from_path, to_path);
}

// ---- handles ---------------------------------------------------------------

fn freeHandle() c.fileHandle_t {
    for (handles[1..], 1..) |*h, i| {
        if (!h.isOpen()) return cast(c_int, i);
    }
    Com_Error(c.ERR_DROP, "FS_HandleForFile: none free");
}

/// The modules give handles and lengths as they like
fn handleOf(f: c.fileHandle_t) *Handle {
    if (f < 0 or c.MAX_FILE_HANDLES <= f) Com_Error(c.ERR_DROP, "FS_FileForHandle: out of reange");
    return &handles[cast(usize, f)];
}

fn openHandle(f: c.fileHandle_t, length: c_int) *Handle {
    const h = handleOf(f);
    if (!h.isOpen()) Com_Error(c.ERR_DROP, "FS_FileForHandle: NULL");
    if (length < 0) Com_Error(c.ERR_DROP, "FS: bad length %i", length);
    return h;
}

/// Not one in a pk3
fn fileOf(f: c.fileHandle_t) *FILE {
    const h = handleOf(f);
    if (h.zip != null) Com_Error(c.ERR_DROP, "FS_FileForHandle: can't get FILE on zip file");
    return h.file orelse Com_Error(c.ERR_DROP, "FS_FileForHandle: NULL");
}

/// From now on what is written is there at once
export fn FS_ForceFlush(f: c.fileHandle_t) void {
    _ = setvbuf(fileOf(f), null, c._IONBF, 0);
}

export fn FS_filelength(f: c.fileHandle_t) c_int {
    const file = fileOf(f);
    const pos = ftell(file);
    _ = fseek(file, 0, SEEK_END);
    const end = ftell(file);
    _ = fseek(file, pos, SEEK_SET);
    return @truncate(end);
}

export fn FS_FCloseFile(f: c.fileHandle_t) void {
    ready();
    const h = handleOf(f);
    if (h.zip) |z| PK3_CloseFile(z);
    if (h.file) |file| _ = fclose(file);
    h.* = .{};
}

/// Opens path, making its folders, and has it in handle f.  0 if it can't.
fn opened(f: c.fileHandle_t, path: [*:0]u8, name: [*:0]const u8, mode: [*:0]const u8) c.fileHandle_t {
    const h = &handles[cast(usize, f)];
    h.file = fopen(path, mode);
    c.Q_strncpyz(&h.name, name, h.name.len);
    h.sync = false;
    return if (h.file != null) f else 0;
}

export fn FS_FOpenFileWrite(name: [*:0]const u8) c.fileHandle_t {
    ready();
    const f = freeHandle();
    const path = homePath(name);
    if (debugging()) Com_Printf("FS_FOpenFileWrite: %s\n", path);
    if (!createPath(path)) return 0;
    // (no Com_DPrintf: the log is opened by this)
    return opened(f, path, name, "wb");
}

/// The game's folder is part of the name for FS_SV_*
export fn FS_SV_FOpenFileWrite(name: [*:0]const u8) c.fileHandle_t {
    ready();
    const path = rootPath(fs_homepath.*.string, name);
    const f = freeHandle();
    if (debugging()) Com_Printf("FS_SV_FOpenFileWrite: %s\n", path);
    if (!createPath(path)) return 0;
    Com_DPrintf("writing to: %s\n", path);
    return opened(f, path, name, "wb");
}

export fn FS_FOpenFileAppend(name: [*:0]const u8) c.fileHandle_t {
    ready();
    const f = freeHandle();
    c.S_ClearSoundBuffer();
    const path = homePath(name);
    if (debugging()) Com_Printf("FS_FOpenFileAppend: %s\n", path);
    if (!createPath(path)) return 0;
    return opened(f, path, name, "ab");
}

/// Below fs_homepath, then fs_basepath.  Returns the length, 0 also if there
/// is none.
export fn FS_SV_FOpenFileRead(name: [*:0]const u8, fp: *align(1) c.fileHandle_t) c_int {
    ready();
    const f = freeHandle();
    const h = &handles[cast(usize, f)];
    c.Q_strncpyz(&h.name, name, h.name.len);
    c.S_ClearSoundBuffer();

    const path = rootPath(fs_homepath.*.string, name);
    if (debugging()) Com_Printf("FS_SV_FOpenFileRead (fs_homepath): %s\n", path);
    h.file = openToRead(path);
    h.sync = false;
    if (h.file == null and !same(fs_homepath.*.string, fs_basepath.*.string)) {
        const base = rootPath(fs_basepath.*.string, name);
        if (debugging()) Com_Printf("FS_SV_FOpenFileRead (fs_basepath): %s\n", base);
        h.file = openToRead(base);
    }
    fp.* = if (h.file != null) f else 0;
    return if (h.file != null) FS_filelength(f) else 0;
}

/// Finds a file in the search path, opens it and returns its length, or -1.
/// Without a handle to put it in: only whether it's there.
export fn FS_FOpenFileRead(filename: ?[*:0]const u8, file: ?*align(1) c.fileHandle_t, unique: c.qboolean) c_int {
    _ = unique; // each file in a pk3 has a reader of its own
    ready();
    var name = filename orelse Com_Error(c.ERR_FATAL, "FS_FOpenFileRead: NULL 'filename' parameter passed\n");
    const out = file orelse return @intFromBool(isThere(name));

    if (name[0] == '/' or name[0] == '\\') name += 1;
    // the key is only read by us, at the start
    if (leaves(name) or (com_fullyInitialized != 0 and contains(name, "q3key"))) {
        out.* = 0;
        return -1;
    }

    const f = freeHandle();
    const h = &handles[cast(usize, f)];
    out.* = f;
    if (openReplacement(name)) |r| {
        h.file = r;
        c.Q_strncpyz(&h.name, name, h.name.len);
        return FS_filelength(f);
    }

    var at = searchpaths;
    while (at) |s| : (at = s.next) {
        if (s.pack) |pack| {
            if (!pack.pure()) continue;
            var found = pack.find(name);
            while (found.next()) |entry| {
                const z = openInPack(pack, entry) orelse {
                    Com_Printf(c.S_COLOR_YELLOW ++ "WARNING: %s in %s is damaged or in an unsupported format\n", entry.name, &pack.filename);
                    continue;
                };
                reference(pack, name);
                if (isMenu(name)) {
                    const size: c_int = cast(c_int, PK3_FileSize(pack.handle, entry.index));
                    if (editMenu(z, size)) |menu| {
                        h.file = menu;
                        c.Q_strncpyz(&h.name, name, h.name.len);
                        return FS_filelength(f);
                    }
                    continue;
                }
                h.zip = z;
                c.Q_strncpyz(&h.name, name, h.name.len);
                if (debugging()) Com_Printf("FS_FOpenFileRead: %s (found in '%s')\n", name, &pack.filename);
                return cast(c_int, PK3_FileSize(pack.handle, entry.index));
            }
        } else if (s.dir) |dir| {
            // a pure server's game has only these from folders
            const own = endsWithAny(name, &.{ ".cfg", ".menu", ".game", ".urtdemo", ".dat" });
            if (num_server_paks != 0 and !own) continue;
            h.file = openToRead(FS_BuildOSPath(&dir.path, &dir.game, name)) orelse continue;
            if (!own) fake_checksum = @intFromBool(c.rand() & 0x7fff == 0x7fff);
            c.Q_strncpyz(&h.name, name, h.name.len);
            if (debugging()) Com_Printf("FS_FOpenFileRead: %s (found in '%s/%s')\n", name, &dir.path, &dir.game);
            return FS_filelength(f);
        }
    }
    out.* = 0;
    return -1;
}

fn isThere(name: [*:0]const u8) bool {
    var at = searchpaths;
    while (at) |s| : (at = s.next) {
        if (s.pack) |pack| {
            var found = pack.find(name);
            if (found.next() != null) return true;
        } else if (s.dir) |dir| {
            _ = fclose(openToRead(FS_BuildOSPath(&dir.path, &dir.game, name)) orelse continue);
            return true;
        }
    }
    return false;
}

/// The game's graphics menus, which offer "Compress Textures:", "Color
/// Depth:" and "Texture Quality:" (its bits), something only OpenGL did;
/// anti-aliasing, supersampling and edge smoothing take their places
fn isMenu(name: [*:0]const u8) bool {
    return same(name, "ui/system.menu") or same(name, "ui/ingame_system.menu");
}

/// An item of a menu: from its type to its cvar, and what that can be
const MenuItem = struct {
    kind: []const u8,
    label: []const u8,
    cvar: []const u8,
    /// after the cvar, up to a closing brace, if it isn't empty
    list: []const u8 = "",
};

const menu_changes = [_][2]MenuItem{
    .{
        .{ .kind = "ITEM_TYPE_YESNO", .label = "\"Compress Textures:\"", .cvar = "cvar \"r_ext_compressed_textures\"" },
        .{ .kind = "ITEM_TYPE_MULTI", .label = "\"Anti-aliasing:\"", .cvar = "cvar \"r_ext_multisample\"", .list = " cvarFloatList { \"Off\" 0 \"2x\" 2 \"4x\" 4 \"8x\" 8 }" },
    },
    .{
        .{ .kind = "ITEM_TYPE_MULTI", .label = "\"Color Depth:\"", .cvar = "cvar \"r_colorbits\"", .list = "cvarFloatList {" },
        .{ .kind = "ITEM_TYPE_MULTI", .label = "\"Supersampling:\"", .cvar = "cvar \"r_supersample\"", .list = " cvarFloatList { \"Off\" 1 \"1.5x\" 1.5 \"2x\" 2 }" },
    },
    .{
        .{ .kind = "ITEM_TYPE_MULTI", .label = "\"Texture Quality:\"", .cvar = "cvar \"r_texturebits\"", .list = "cvarFloatList {" },
        .{ .kind = "ITEM_TYPE_MULTI", .label = "\"Edge Smoothing:\"", .cvar = "cvar \"r_edgeAA\"", .list = " cvarFloatList { \"Off\" 0 \"FXAA\" 1 \"SMAA\" 2 }" },
    },
};

/// The text (of allocator a) with an item changed; null if that isn't there
/// as in Urban Terror 4.3
fn changeItem(a: std.mem.Allocator, text: []const u8, from: MenuItem, to: MenuItem) ?[]u8 {
    const at = std.mem.find(u8, text, from.label) orelse return null;
    const k = std.mem.findLast(u8, text[0..at], from.kind) orelse return null;
    if (40 <= at - k) return null;
    const v = std.mem.find(u8, text[at..], from.cvar) orelse return null;
    if (40 <= v) return null;
    var end = at + v + from.cvar.len;
    if (from.list.len != 0) {
        const l = std.mem.find(u8, text[end..], from.list) orelse return null;
        if (40 <= l) return null;
        const e = std.mem.findScalar(u8, text[end + l ..], '}') orelse return null;
        end += l + e + 1;
    }
    return std.mem.concat(a, u8, &.{ text[0..k], to.kind, text[k + from.kind.len .. at], to.label, text[at + from.label.len .. at + v], to.cvar, to.list, text[end..] }) catch null;
}

/// The menu read from z (which it closes) with the items changed that are
/// there as in Urban Terror 4.3
fn editMenu(z: *Pk3File, size: c_int) ?*FILE {
    const a = std.heap.c_allocator;
    var text = a.alloc(u8, cast(usize, size)) catch {
        PK3_CloseFile(z);
        return null;
    };
    defer a.free(text);
    const got = PK3_Read(z, text.ptr, size);
    PK3_CloseFile(z);
    if (got != size) return null;
    for (menu_changes) |change| {
        const new = changeItem(a, text, change[0], change[1]) orelse continue;
        a.free(text);
        text = new;
    }
    const f = tmpfile() orelse return null;
    _ = fwrite(text.ptr, 1, text.len, f);
    _ = fseek(f, 0, SEEK_SET);
    return f;
}

fn openReplacement(name: [*:0]const u8) ?*FILE {
    for (replacements) |r| {
        if (!same(name, r[0])) continue;
        const f = tmpfile() orelse return null; // what the pk3s have
        _ = fwrite(r[1].ptr, 1, r[1].len, f);
        _ = fseek(f, 0, SEEK_SET);
        return f;
    }
    return null;
}

fn openInPack(pack: *Pack, entry: *const PakFile) ?*Pk3File {
    const z = PK3_OpenFile(pack.handle, entry.index) orelse return null;
    if (PK3_FileSize(pack.handle, entry.index) < std.math.maxInt(c_int)) return z;
    PK3_CloseFile(z);
    return null;
}

/// Notes what a pk3 is used for: clients must have it then.  Not for what is
/// loaded from all pk3s.
fn reference(pack: *Pack, name: [*:0]const u8) void {
    if (!endsWithAny(name, &.{ ".shader", ".txt", ".cfg", ".config", ".bot", ".arena", ".menu" }) and !contains(name, "levelshots")) pack.referenced |= c.FS_GENERAL_REF;
    if (contains(name, "qagame.qvm")) pack.referenced |= c.FS_QAGAME_REF;
    if (contains(name, "cgame.qvm")) pack.referenced |= c.FS_CGAME_REF;
    if (contains(name, "ui.qvm")) pack.referenced |= c.FS_UI_REF;
}

// ---- reading and writing ---------------------------------------------------

export fn FS_Read2(buffer: ?*anyopaque, length: c_int, f: c.fileHandle_t) c_int {
    ready();
    if (f == 0) return 0;
    return FS_Read(buffer, length, f);
}

export fn FS_Read(buffer: ?*anyopaque, length: c_int, f: c.fileHandle_t) c_int {
    ready();
    if (f == 0) return 0;
    const h = openHandle(f, length);
    if (h.zip) |z| return PK3_Read(z, buffer, length);

    const to = @as([*c]u8, @ptrCast(buffer))[0..cast(usize, length)];
    var done: usize = 0;
    var tries: u32 = 0;
    while (done < to.len and tries < 2) {
        const n = fread(to.ptr + done, 1, to.len - done, h.file.?);
        if (n == 0) tries += 1; // a CD's reader needs a second one at times
        done += n;
    }
    return cast(c_int, done);
}

export fn FS_Write(buffer: ?*const anyopaque, length: c_int, f: c.fileHandle_t) c_int {
    ready();
    if (f == 0) return 0;
    const h = openHandle(f, length);
    const file = fileOf(f);
    const from = @as([*c]const u8, @ptrCast(buffer))[0..cast(usize, length)];
    var done: usize = 0;
    var tries: u32 = 0;
    while (done < from.len) {
        const n = fwrite(from.ptr + done, 1, from.len - done, file);
        if (n == 0) {
            tries += 1;
            if (tries == 2) {
                Com_Printf("FS_Write: 0 bytes written\n");
                return 0;
            }
        }
        done += n;
    }
    if (h.sync) _ = fflush(file);
    return length;
}

export fn FS_Seek(f: c.fileHandle_t, offset: c_long, origin: c_int) c_int {
    ready();
    const h = openHandle(f, 0);
    // (so one from where it is goes twice as far, which mods may count on)
    if (h.streamed) {
        h.streamed = false;
        _ = FS_Seek(f, offset, origin);
        h.streamed = true;
    }

    if (h.zip) |z| {
        if (offset < 0 or origin == c.FS_SEEK_END) {
            Com_Error(c.ERR_FATAL, "Negative offsets and FS_SEEK_END not implemented for FS_Seek on pk3 file contents\n");
        }
        if (origin == c.FS_SEEK_SET) {
            PK3_Rewind(z);
        } else if (origin != c.FS_SEEK_CUR) Com_Error(c.ERR_FATAL, "Bad origin in FS_Seek\n");
        // there's no way but to read it
        var buffer: [65536]u8 = undefined;
        var rest: c_int = @truncate(offset);
        while (buffer.len < rest) : (rest -= buffer.len) _ = FS_Read(&buffer, buffer.len, f);
        _ = FS_Read(&buffer, rest, f);
        return @truncate(offset);
    }

    return fseek(h.file.?, offset, switch (origin) {
        c.FS_SEEK_CUR => SEEK_CUR,
        c.FS_SEEK_END => SEEK_END,
        c.FS_SEEK_SET => SEEK_SET,
        else => Com_Error(c.ERR_FATAL, "Bad origin in FS_Seek\n"),
    });
}

/// With the C library's whence, and not in a pk3
export fn FS_FSeek(f: c.fileHandle_t, offset: c_long, whence: c_int) c_int {
    return fseek(fileOf(f), offset, whence);
}

export fn FS_FTell(f: c.fileHandle_t) c_int {
    const h = handleOf(f);
    if (h.zip) |z| return @truncate(PK3_Tell(z));
    return @truncate(ftell(h.file orelse return -1));
}

export fn FS_Flush(f: c.fileHandle_t) void {
    if (handleOf(f).file) |file| _ = fflush(file);
}

/// The modules'.  Returns the length when it's to be read, 0 when written; -1
/// if it can't be opened.
export fn FS_FOpenFileByMode(qpath: ?[*:0]const u8, file: ?*align(1) c.fileHandle_t, mode: c.fsMode_t) c_int {
    const f = file orelse return if (mode == c.FS_READ) FS_FOpenFileRead(qpath, null, c.qtrue) else -1;
    const size = switch (mode) {
        c.FS_READ => FS_FOpenFileRead(qpath, f, c.qtrue),
        c.FS_WRITE, c.FS_APPEND, c.FS_APPEND_SYNC => size: {
            f.* = if (mode == c.FS_WRITE) FS_FOpenFileWrite(qpath.?) else FS_FOpenFileAppend(qpath.?);
            break :size @as(c_int, if (f.* == 0) -1 else 0);
        },
        else => Com_Error(c.ERR_FATAL, "FSH_FOpenFile: bad mode"),
    };
    if (f.* != 0) {
        const h = handleOf(f.*);
        h.size = size;
        h.streamed = mode == c.FS_READ;
        h.sync = mode == c.FS_APPEND_SYNC;
    }
    return size;
}

// ---- whole files -----------------------------------------------------------

/// The one there was no memory for, which is an error that doesn't come back
var loading: c.fileHandle_t = 0;

fn journaling(mode: c_int) bool {
    return c.com_journal != null and c.com_journal.*.integer == mode;
}

/// Loads a file into the hunk's temporary memory, with a 0 behind it, and
/// returns its length, or -1.  Without a buffer: only the length.
export fn FS_ReadFile(qpath_in: ?[*:0]const u8, buffer: ?*align(1) ?*anyopaque) c_int {
    ready();
    if (loading != 0) {
        const f = loading;
        loading = 0;
        FS_FCloseFile(f);
    }
    if (qpath_in == null or qpath_in.?[0] == 0) Com_Error(c.ERR_FATAL, "FS_ReadFile with empty name\n");
    const qpath = qpath_in.?;

    // configs are in the journal's other file
    const config = contains(qpath, ".cfg");
    if (config and journaling(2)) return fromJournal(qpath, buffer);

    var f: c.fileHandle_t = 0;
    var size = FS_FOpenFileRead(qpath, &f, c.qfalse);
    if (f == 0) {
        if (buffer) |b| b.* = null;
        if (config and journaling(1)) {
            Com_DPrintf("Writing zero for %s to journal file.\n", qpath);
            size = 0;
            toJournal(size, null);
        }
        return -1;
    }

    const b = buffer orelse {
        if (config and journaling(1)) {
            Com_DPrintf("Writing len for %s to journal file.\n", qpath);
            toJournal(size, null);
        }
        FS_FCloseFile(f);
        return size;
    };

    loading = f;
    const buf: [*]u8 = @ptrCast(c.Hunk_AllocateTempMemory(size + 1));
    loading = 0;
    b.* = buf;
    load_stack += 1;
    _ = FS_Read(buf, size, f);
    buf[cast(usize, size)] = 0;
    FS_FCloseFile(f);

    if (config and journaling(1)) {
        Com_DPrintf("Writing %s to journal file.\n", qpath);
        toJournal(size, buf);
    }
    return size;
}

fn toJournal(size: c_int, data: ?[*]const u8) void {
    _ = FS_Write(&size, @sizeOf(c_int), c.com_journalDataFile);
    if (data) |d| _ = FS_Write(d, size, c.com_journalDataFile);
    FS_Flush(c.com_journalDataFile);
}

fn fromJournal(qpath: [*:0]const u8, buffer: ?*align(1) ?*anyopaque) c_int {
    Com_DPrintf("Loading %s from journal file.\n", qpath);
    var size: c_int = 0;
    const whole = FS_Read(&size, @sizeOf(c_int), c.com_journalDataFile) == @sizeOf(c_int);
    if (whole and (size < 0 or size == std.math.maxInt(c_int))) Com_Error(c.ERR_FATAL, "Read from journalDataFile failed");
    const b = buffer orelse return if (!whole) -1 else if (size == 0) 1 else size; // (1: old journals)
    if (!whole or size == 0) { // 0: there was none
        b.* = null;
        return -1;
    }
    const buf: [*]u8 = @ptrCast(c.Hunk_AllocateTempMemory(size + 1));
    b.* = buf;
    if (FS_Read(buf, size, c.com_journalDataFile) != size) Com_Error(c.ERR_FATAL, "Read from journalDataFile failed");
    load_stack += 1;
    buf[cast(usize, size)] = 0;
    return size;
}

export fn FS_FreeFile(buffer: ?*anyopaque) void {
    ready();
    if (buffer == null) Com_Error(c.ERR_FATAL, "FS_FreeFile(NULL)");
    load_stack -= 1;
    c.Hunk_FreeTempMemory(buffer);
    if (load_stack == 0) c.Hunk_ClearTempMemory();
}

export fn FS_WriteFile(qpath: ?[*:0]const u8, buffer: ?*const anyopaque, size: c_int) void {
    ready();
    if (qpath == null or buffer == null) Com_Error(c.ERR_FATAL, "FS_WriteFile: NULL parameter");
    const f = FS_FOpenFileWrite(qpath.?);
    if (f == 0) {
        Com_Printf("Failed to open %s\n", qpath.?);
        return;
    }
    _ = FS_Write(buffer, size, f);
    FS_FCloseFile(f);
}

export fn FS_LoadStack() c_int {
    return load_stack;
}

export fn FS_Initialized() c.qboolean {
    return @intFromBool(searchpaths != null);
}

// ---- pk3 files -------------------------------------------------------------

/// 1 if a pk3 that counts has the file, and that pk3's pure checksum
export fn FS_FileIsInPAK(filename: ?[*:0]const u8, checksum: ?*align(1) c_int) c_int {
    ready();
    var name = filename orelse Com_Error(c.ERR_FATAL, "FS_FOpenFileRead: NULL 'filename' parameter passed\n");
    if (name[0] == '/' or name[0] == '\\') name += 1;
    if (leaves(name)) return -1;
    var it = packs();
    while (it.next()) |pack| {
        if (!pack.pure()) continue;
        var found = pack.find(name);
        if (found.next() == null) continue;
        if (checksum) |sum| sum.* = pack.pure_checksum;
        return 1;
    }
    return -1;
}

fn blockChecksum(data: []const u8) c_int {
    return std.mem.littleToNative(c_int, @bitCast(c.Com_BlockChecksum(data.ptr, cast(c_int, data.len))));
}

/// A pk3's names in a hash table, and its checksums: of the CRCs of the files
/// that aren't empty, and the pure one of these and the server's feed
fn loadPack(path: [*:0]const u8, basename: [*:0]const u8) ?*Pack {
    const handle = PK3_Open(path) orelse return null;
    const num_files = PK3_NumFiles(handle);
    const n: usize = cast(usize, num_files);
    pack_files += num_files;

    var names: usize = 0;
    for (0..n) |i| names += len(PK3_FileName(handle, cast(c_int, i))) + 1;
    const block: [*]align(8) u8 = @ptrCast(@alignCast(c.Z_Malloc(cast(c_int, n * @sizeOf(PakFile) + names))));
    const files: [*]PakFile = @ptrCast(block);
    var name = block + n * @sizeOf(PakFile);

    const longs: [*]c_int = @ptrCast(@alignCast(c.Z_Malloc(cast(c_int, (n + 1) * @sizeOf(c_int)))));
    longs[0] = std.mem.nativeToLittle(c_int, checksum_feed);
    var num_longs: usize = 1;

    var hash_size: usize = 1;
    while (hash_size <= 1024 and hash_size <= n) hash_size *= 2;
    const pack: *Pack = @ptrCast(@alignCast(c.Z_Malloc(cast(c_int, @sizeOf(Pack) + hash_size * @sizeOf(?*PakFile)))));
    pack.hash_size = hash_size;
    @memset(pack.table(), null);
    c.Q_strncpyz(&pack.filename, path, pack.filename.len);
    c.Q_strncpyz(&pack.basename, basename, pack.basename.len);
    const base: [*:0]u8 = @ptrCast(&pack.basename);
    if (4 < len(base) and endsWith(base, ".pk3")) base[len(base) - 4] = 0;
    pack.handle = handle;
    pack.num_files = num_files;
    pack.files = files;

    for (files[0..n], 0..) |*file, i| {
        const index: c_int = cast(c_int, i);
        if (PK3_FileSize(handle, index) != 0) {
            longs[num_longs] = @bitCast(std.mem.nativeToLittle(c_uint, PK3_FileCRC(handle, index)));
            num_longs += 1;
        }
        const stored = std.mem.span(PK3_FileName(handle, index));
        for (name[0..stored.len], stored) |*to, ch| to.* = std.ascii.toLower(ch);
        name[stored.len] = 0;
        file.name = @ptrCast(name);
        name += stored.len + 1;
        file.index = index;
        const bucket = &pack.table()[hashOf(file.name, hash_size)];
        file.next = bucket.*;
        bucket.* = file;
    }
    pack.checksum = blockChecksum(std.mem.sliceAsBytes(longs[1..num_longs]));
    pack.pure_checksum = blockChecksum(std.mem.sliceAsBytes(longs[0..num_longs]));
    c.Z_Free(longs);
    return pack;
}

// ---- lists of files --------------------------------------------------------

/// How long the folders in a name are, and how many
fn folders(name: [*:0]const u8) struct { usize, i32 } {
    var length: usize = 0;
    var depth: i32 = 0;
    for (std.mem.span(name), 0..) |ch, i| {
        if (ch != '/' and ch != '\\') continue;
        length = i;
        depth += 1;
    }
    return .{ length, depth };
}

const List = struct {
    names: [max_found][*c]u8 = undefined,
    n: usize = 0,

    /// Each name once, until it's full
    fn add(l: *List, name: [*c]const u8) void {
        if (l.n == max_found - 1) return;
        for (l.names[0..l.n]) |other| {
            if (same(name, other)) return;
        }
        l.names[l.n] = c.CopyString(name);
        l.n += 1;
    }
};

/// The files of all search paths in a folder (or at most two further down, in
/// pk3s) with an extension, or else by a filter.  Null if there is none.
fn listFiles(path: ?[*:0]const u8, extension: ?[*:0]const u8, filter: ?[*:0]u8, numfiles: *align(1) c_int) [*c][*c]u8 {
    ready();
    numfiles.* = 0;
    const dir = path orelse return null;
    const ext = std.mem.span(extension orelse "");
    var dir_len = len(dir);
    if (dir_len != 0 and (dir[dir_len - 1] == '\\' or dir[dir_len - 1] == '/')) dir_len -= 1;
    const dir_depth = folders(dir)[1];

    var list: List = .{};
    var at = searchpaths;
    while (at) |s| : (at = s.next) {
        if (s.pack) |pack| {
            if (!pack.pure()) continue;
            for (pack.files[0..cast(usize, pack.num_files)]) |file| {
                if (filter) |f| {
                    if (c.Com_FilterPath(f, file.name, c.qfalse) != 0) list.add(file.name);
                    continue;
                }
                const length, const depth = folders(file.name);
                if (2 < depth - dir_depth or length < dir_len or c.Q_stricmpn(file.name, dir, cast(c_int, dir_len)) != 0) continue;
                if (!endsWith(file.name, ext)) continue;
                list.add(file.name + dir_len + @intFromBool(dir_len != 0)); // and the slash
            }
        } else if (s.dir) |d| {
            if (num_server_paks != 0) continue;
            var n: c_int = 0;
            const found = c.Sys_ListFiles(FS_BuildOSPath(&d.path, &d.game, dir), ext, filter, &n, c.qfalse);
            for (0..cast(usize, n)) |i| list.add(found[i]);
            c.Sys_FreeFileList(found);
        }
    }
    if (list.n == 0) return null;
    numfiles.* = cast(c_int, list.n);
    const copy: [*][*c]u8 = @ptrCast(@alignCast(c.Z_Malloc(cast(c_int, (list.n + 1) * @sizeOf([*c]u8)))));
    @memcpy(copy[0..list.n], list.names[0..list.n]);
    copy[list.n] = null;
    return copy;
}

export fn FS_ListFiles(path: ?[*:0]const u8, extension: ?[*:0]const u8, numfiles: *align(1) c_int) [*c][*c]u8 {
    return listFiles(path, extension, null, numfiles);
}

export fn FS_FreeFileList(list: [*c][*c]u8) void {
    ready();
    if (list == null) return;
    var i: usize = 0;
    while (list[i] != null) : (i += 1) c.Z_Free(list[i]);
    c.Z_Free(@ptrCast(list));
}

/// The modules': names one after the other, and how many there was room for
export fn FS_GetFileList(path: ?[*:0]const u8, extension: ?[*:0]const u8, listbuf: [*]u8, bufsize: c_int) c_int {
    listbuf[0] = 0;
    if (same(path, "$modlist")) return FS_GetModList(listbuf, bufsize);
    var n: c_int = 0;
    const files = listFiles(path, extension, null, &n);
    var total: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(files[i])));
        if (bufsize <= cast(i64, total + name.len + 2)) break;
        @memcpy(listbuf[total..][0 .. name.len + 1], name.ptr[0 .. name.len + 1]);
        total += name.len + 1;
    }
    FS_FreeFileList(files);
    return cast(c_int, i);
}

fn count(list: [*c][*c]u8) usize {
    var n: usize = 0;
    if (list != null) while (list[n] != null) {
        n += 1;
    };
    return n;
}

fn hasPaks(base: [*c]const u8, name: [*c]const u8) bool {
    var n: c_int = 0;
    c.Sys_FreeFileList(c.Sys_ListFiles(FS_BuildOSPath(base, name, ""), ".pk3", null, &n, c.qfalse));
    return 0 < n;
}

/// The folders next to the game's that have a pk3, each name followed by its
/// description.txt's beginning, or the name again
export fn FS_GetModList(listbuf: [*]u8, bufsize: c_int) c_int {
    listbuf[0] = 0;
    var dummy: c_int = 0;
    const roots = [_][*c][*c]u8{
        c.Sys_ListFiles(fs_homepath.*.string, null, null, &dummy, c.qtrue),
        c.Sys_ListFiles(fs_basepath.*.string, null, null, &dummy, c.qtrue),
    };
    const n = count(roots[0]) + count(roots[1]);
    const dirs: [*][*c]u8 = @ptrCast(@alignCast(c.Z_Malloc(cast(c_int, (n + 1) * @sizeOf([*c]u8)))));
    var at: usize = 0;
    for (roots) |root| {
        if (root == null) continue;
        const k = count(root);
        @memcpy(dirs[at..][0..k], root[0..k]);
        at += k;
        c.Z_Free(@ptrCast(root)); // (not the names)
    }
    dirs[n] = null;

    var mods: c_int = 0;
    var total: usize = 0;
    for (dirs[0..n], 0..) |name, i| {
        for (dirs[0..i]) |other| {
            if (same(other, name)) break;
        } else {
            if (same(name, c.BASEGAME) or name[0] == '.') continue;
            if (!hasPaks(fs_basepath.*.string, name) and !hasPaks(fs_homepath.*.string, name)) continue;
            var text: [c.MAX_OSPATH:0]u8 = undefined;
            describe(name, &text);
            const sizes = [_]usize{ len(@ptrCast(name)) + 1, len(&text) + 1 };
            if (bufsize <= cast(i64, total + sizes[0] + sizes[1] + 2)) break;
            for ([_][*c]const u8{ name, &text }, sizes) |from, size| {
                @memcpy(listbuf[total..][0..size], from[0..size]);
                total += size;
            }
            mods += 1;
        }
    }
    c.Sys_FreeFileList(dirs);
    return mods;
}

fn describe(name: [*c]const u8, text: *[c.MAX_OSPATH:0]u8) void {
    var f: c.fileHandle_t = 0;
    Com_sprintf(text, text.len, "%s/description.txt", name);
    const size = FS_SV_FOpenFileRead(text, &f);
    if (0 < size and f != 0) {
        text[fread(text, 1, 48, fileOf(f))] = 0;
    } else {
        c.Q_strncpyz(text, name, text.len);
    }
    if (f != 0) FS_FCloseFile(f);
}

/// By name, in any case; those that are the same stay as they were
fn sortNames(list: [*c][*c]u8, n: c_int) void {
    if (n == 0) return;
    std.sort.insertion([*c]u8, list[0..cast(usize, n)], {}, struct {
        fn less(_: void, a: [*c]u8, b: [*c]u8) bool {
            return order(@ptrCast(a), @ptrCast(b)) == .lt;
        }
    }.less);
}

/// Calls back with each file a console line could be completed to
export fn FS_FilenameCompletion(dir: [*:0]const u8, ext: [*:0]const u8, strip: c.qboolean, callback: *const fn ([*c]const u8) callconv(.c) void) void {
    var n: c_int = 0;
    const names = listFiles(dir, ext, null, &n);
    sortNames(names, n);
    for (0..cast(usize, n)) |i| {
        var name: [c.MAX_STRING_CHARS:0]u8 = undefined;
        slashes(@ptrCast(names[i]));
        c.Q_strncpyz(&name, names[i], name.len);
        if (strip != 0) c.COM_StripExtension(&name, &name);
        callback(&name);
    }
    FS_FreeFileList(names);
}

// ---- commands --------------------------------------------------------------

fn FS_Dir_f() callconv(.c) void {
    const args = c.Cmd_Argc();
    if (args < 2 or 3 < args) {
        Com_Printf("usage: dir <directory> [extension]\n");
        return;
    }
    const path = c.Cmd_Argv(1);
    const extension: [*c]const u8 = if (args == 2) "" else c.Cmd_Argv(2);
    Com_Printf("Directory of %s %s\n", path, extension);
    Com_Printf("---------------\n");
    var n: c_int = 0;
    const names = listFiles(path, extension, null, &n);
    for (0..cast(usize, n)) |i| Com_Printf("%s\n", names[i]);
    FS_FreeFileList(names);
}

/// The fdir command
fn FS_NewDir_f() callconv(.c) void {
    if (c.Cmd_Argc() < 2) {
        Com_Printf("usage: fdir <filter>\n");
        Com_Printf("example: fdir *q3dm*.bsp\n");
        return;
    }
    const filter = c.Cmd_Argv(1);
    Com_Printf("---------------\n");
    var n: c_int = 0;
    const names = listFiles("", "", filter, &n);
    sortNames(names, n);
    for (0..cast(usize, n)) |i| {
        slashes(@ptrCast(names[i]));
        Com_Printf("%s\n", names[i]);
    }
    Com_Printf("%d files listed\n", n);
    FS_FreeFileList(names);
}

fn FS_Path_f() callconv(.c) void {
    Com_Printf("Current search path:\n");
    var at = searchpaths;
    while (at) |s| : (at = s.next) {
        if (s.pack) |pack| {
            Com_Printf("%s (%i files)\n", &pack.filename, pack.num_files);
            if (num_server_paks != 0) Com_Printf(if (pack.pure()) "    on the pure list\n" else "    not on the pure list\n");
        } else if (s.dir) |dir| {
            Com_Printf("%s/%s\n", &dir.path, &dir.game);
        }
    }
    Com_Printf("\n");
    for (handles[1..], 1..) |*h, i| {
        if (h.isOpen()) Com_Printf("handle %i: %s\n", cast(c_int, i), &h.name);
    }
}

/// Has a pk3 count as used
fn FS_TouchFile_f() callconv(.c) void {
    if (c.Cmd_Argc() != 2) {
        Com_Printf("Usage: touchFile <file>\n");
        return;
    }
    var f: c.fileHandle_t = 0;
    _ = FS_FOpenFileRead(c.Cmd_Argv(1), &f, c.qfalse);
    if (f != 0) FS_FCloseFile(f);
}

// ---- the search path -------------------------------------------------------

/// A folder, with all pk3 files in it in front of it, the last by name first
fn addGameDirectory(path: [*c]const u8, game: [*c]const u8) void {
    var at = searchpaths;
    while (at) |s| : (at = s.next) {
        const dir = s.dir orelse continue;
        if (same(&dir.path, path) and same(&dir.game, game)) return; // there already
    }
    c.Q_strncpyz(&gamedir, game, gamedir.len);

    const dir: *Directory = @ptrCast(@alignCast(c.Z_Malloc(@sizeOf(Directory))));
    c.Q_strncpyz(&dir.path, path, dir.path.len);
    c.Q_strncpyz(&dir.game, game, dir.game.len);
    addSearchPath(null, dir);

    var n: c_int = 0;
    const names = c.Sys_ListFiles(rootPath(path, game), ".pk3", null, &n, c.qfalse);
    sortNames(names, n);
    for (0..cast(usize, n)) |i| {
        const name: [*:0]const u8 = @ptrCast(names[i]);
        const pack = loadPack(FS_BuildOSPath(path, game, name), name) orelse continue;
        c.Q_strncpyz(&pack.gamename, game, pack.gamename.len); // for downloads
        addSearchPath(pack, null);
    }
    c.Sys_FreeFileList(names);
}

fn addSearchPath(pack: ?*Pack, dir: ?*Directory) void {
    const s: *SearchPath = @ptrCast(@alignCast(c.Z_Malloc(@sizeOf(SearchPath))));
    s.* = .{ .next = searchpaths, .pack = pack, .dir = dir };
    searchpaths = s;
}

/// Frees everything; nothing works until the next start
export fn FS_Shutdown(closemfp: c.qboolean) void {
    _ = closemfp;
    c.S_StopBackgroundTrack(); // it's read from a file that is closed here
    for (&handles, 0..) |*h, i| {
        // (a file in a pk3 can't be read once that is closed)
        if (h.size != 0 or h.zip != null) FS_FCloseFile(cast(c_int, i));
    }
    while (searchpaths) |s| {
        searchpaths = s.next;
        if (s.pack) |pack| {
            PK3_Close(pack.handle);
            c.Z_Free(pack.files);
            c.Z_Free(pack);
        }
        if (s.dir) |dir| c.Z_Free(dir);
        c.Z_Free(s);
    }
    pack_files = 0;
    for ([_][*:0]const u8{ "path", "dir", "fdir", "touchFile" }) |name| c.Cmd_RemoveCommand(name);
}

/// A pure server's pk3 files come first, in its order
fn reorderPurePaks() void {
    reordered = false;
    if (num_server_paks == 0) return;
    var insert = &searchpaths; // those before are in order
    for (server_paks[0..num_server_paks]) |sum| {
        var link = insert;
        while (link.*) |s| : (link = &s.next) {
            const pack = s.pack orelse continue;
            if (pack.checksum != sum) continue;
            reordered = true;
            link.* = s.next;
            s.next = insert.*;
            insert.* = s;
            insert = &s.next;
            break;
        }
    }
}

/// A game's folders below fs_basepath and then fs_homepath, if that's another
fn addGame(game: [*c]const u8) void {
    if (fs_basepath.*.string[0] != 0) addGameDirectory(fs_basepath.*.string, game);
    if (fs_homepath.*.string[0] != 0 and !same(fs_homepath.*.string, fs_basepath.*.string)) addGameDirectory(fs_homepath.*.string, game);
}

fn startup() void {
    Com_Printf("----- FS_Startup -----\n");
    fs_debug = c.Cvar_Get("fs_debug", "0", 0);
    fs_basepath = c.Cvar_Get("fs_basepath", c.Sys_DefaultInstallPath(), c.CVAR_INIT);
    fs_basegame = c.Cvar_Get("fs_basegame", "", c.CVAR_INIT);
    const use_default = c.Cvar_Get("use_defaultHomePath", "1", c.CVAR_INIT | c.CVAR_SYSTEMINFO);
    var home: [*c]const u8 = if (use_default.*.integer != 0) c.Sys_DefaultHomePath() else "";
    if (home == null or home[0] == 0) home = fs_basepath.*.string;
    fs_homepath = c.Cvar_Get("fs_homepath", home, c.CVAR_INIT);
    fs_game = c.Cvar_Get("fs_game", "q3ut4", c.CVAR_INIT | c.CVAR_SYSTEMINFO);

    addGame(c.BASEGAME);
    // a mod's mod, and the mod
    for ([_][*c]c.cvar_t{ fs_basegame, fs_game }) |game| {
        if (game.*.string[0] != 0 and !same(game.*.string, c.BASEGAME)) addGame(game.*.string);
    }

    Com_ReadCDKey(c.BASEGAME);
    const fs = c.Cvar_Get("fs_game", "", c.CVAR_INIT | c.CVAR_SYSTEMINFO);
    if (fs != null and fs.*.string[0] != 0) Com_AppendCDKey(fs.*.string);

    c.Cmd_AddCommand("path", &FS_Path_f);
    c.Cmd_AddCommand("dir", &FS_Dir_f);
    c.Cmd_AddCommand("fdir", &FS_NewDir_f);
    c.Cmd_AddCommand("touchFile", &FS_TouchFile_f);

    reorderPurePaks();
    FS_Path_f();
    fs_game.*.modified = c.qfalse;
    Com_Printf("----------------------\n");
    Com_Printf("%d files in pk3 files\n", pack_files);
}

/// This one works: to go back to
fn remember() void {
    c.Q_strncpyz(&last_base, fs_basepath.*.string, last_base.len);
    c.Q_strncpyz(&last_game, fs_game.*.string, last_game.len);
}

export fn FS_InitFilesystem() void {
    // the command line is run later, but these are needed now
    for ([_][*:0]const u8{ "fs_basepath", "fs_homepath", "fs_game" }) |name| c.Com_StartupVariable(name);
    startup();
    // rather now than when there's no font to say it
    if (FS_ReadFile("default.cfg", null) <= 0) Com_Error(c.ERR_FATAL, "Couldn't load default.cfg");
    remember();
}

/// Starts again, for another fs_game, server or new pk3 files
export fn FS_Restart(feed: c_int) void {
    FS_Shutdown(c.qfalse);
    checksum_feed = feed;
    pak0PureChecksum();
    startup();

    if (FS_ReadFile("default.cfg", null) <= 0) {
        // as with a server that isn't of this game
        if (last_base[0] == 0) Com_Error(c.ERR_FATAL, "Couldn't load default.cfg");
        FS_PureServerSetLoadedPaks("", "");
        c.Cvar_Set("fs_basepath", &last_base);
        c.Cvar_Set("fs_game", &last_game);
        last_base[0] = 0;
        last_game[0] = 0;
        FS_Restart(feed);
        Com_Error(c.ERR_DROP, "Invalid game folder\nIt may be because you are running a different version from this server. Please check that you are up to date on www.urbanterror.info\n");
    }
    if (!same(fs_game.*.string, &last_game) and c.Com_SafeMode() == 0) c.Cbuf_AddText("exec q3config.cfg\n");
    remember();
}

export fn FS_ConditionalRestart(feed: c_int) c.qboolean {
    if (fs_game.*.modified == 0 and feed == checksum_feed) return c.qfalse;
    FS_Restart(feed);
    return c.qtrue;
}

// ---- pure servers and downloads --------------------------------------------

fn pak0PureChecksum() void {
    var buffer: [pak0_headers.len]u8 = pak0_headers.*;
    std.mem.writeInt(c_int, buffer[0..4], checksum_feed, .little);
    pak0_pure_checksum = blockChecksum(&buffer);
}

/// Whether one is pak0.  Servers say they have it when they haven't.
fn havePak0() bool {
    var it = packs();
    while (it.next()) |pack| {
        if (c.strcmp(&pack.basename, "pak0") == 0) return true;
    }
    return false;
}

/// Numbers or names one after the other, in a string that stays
fn Joined(comptime size: usize) type {
    return struct {
        text: [size:0]u8 = @splat(0),

        fn clear(j: *@This()) void {
            j.text[0] = 0;
        }
        fn add(j: *@This(), s: [*c]const u8) void {
            c.Q_strcat(&j.text, size, s);
        }
        fn addNumber(j: *@This(), n: c_int) void {
            j.add(va("%i ", n));
        }
        fn addSpace(j: *@This()) void {
            if (j.text[0] != 0) j.add(" ");
        }
    };
}

var game_checksum: Joined(c.MAX_STRING_TOKENS) = .{};
var loaded_checksums: Joined(c.BIG_INFO_STRING) = .{};
var loaded_names: Joined(c.BIG_INFO_STRING * 4) = .{};
var loaded_pure: Joined(c.BIG_INFO_STRING) = .{};
var referenced_checksums: Joined(c.BIG_INFO_STRING) = .{};
var referenced_pure: Joined(c.BIG_INFO_STRING) = .{};
var referenced_list: Joined(c.BIG_INFO_STRING) = .{};

/// Of the pk3 with the server's game
export fn FS_GamePureChecksum() [*:0]const u8 {
    game_checksum.clear();
    var it = packs();
    while (it.next()) |pack| {
        if (pack.referenced & c.FS_QAGAME_REF != 0) Com_sprintf(&game_checksum.text, c.MAX_STRING_TOKENS, "%d", pack.checksum);
    }
    return &game_checksum.text;
}

/// The same as FS_LoadedPakChecksums in bytes; returns how many, 0 if there
/// isn't the room
export fn FS_LoadedPakChecksumsBlob(dst: [*]u8, dstlen: c_int) c_int {
    var n: usize = 0;
    var it = packs();
    while (it.next()) |pack| : (n += 4) {
        if (dstlen <= cast(i64, n + 4)) return 0;
        std.mem.writeInt(c_int, dst[n..][0..4], pack.checksum, .little);
    }
    return cast(c_int, n);
}

/// What a pure server sends to its clients
export fn FS_LoadedPakChecksums() [*:0]const u8 {
    loaded_checksums.clear();
    var it = packs();
    while (it.next()) |pack| loaded_checksums.addNumber(pack.checksum);
    if (!havePak0()) loaded_checksums.addNumber(pak0_checksum);
    return &loaded_checksums.text;
}

export fn FS_LoadedPakNames() [*:0]const u8 {
    loaded_names.clear();
    var it = packs();
    while (it.next()) |pack| {
        loaded_names.addSpace();
        loaded_names.add(&pack.basename);
    }
    if (!havePak0()) {
        loaded_names.addSpace();
        loaded_names.add("pak0");
    }
    return &loaded_names.text;
}

/// To compare with what clients send back
export fn FS_LoadedPakPureChecksums() [*:0]const u8 {
    loaded_pure.clear();
    var it = packs();
    while (it.next()) |pack| loaded_pure.addNumber(pack.pure_checksum);
    if (!havePak0()) loaded_pure.addNumber(pak0_pure_checksum);
    return &loaded_pure.text;
}

/// What a client may have to download
export fn FS_ReferencedPakChecksums() [*:0]const u8 {
    referenced_checksums.clear();
    var it = packs();
    while (it.next()) |pack| {
        if (pack.referenced != 0) referenced_checksums.addNumber(pack.checksum);
    }
    return &referenced_checksums.text;
}

export fn FS_ReferencedPakNames() [*:0]const u8 {
    referenced_list.clear();
    var it = packs();
    while (it.next()) |pack| {
        referenced_list.addSpace(); // (for those not referenced too)
        if (pack.referenced == 0) continue;
        for ([_][*c]const u8{ &pack.gamename, "/", &pack.basename }) |s| referenced_list.add(s);
    }
    return &referenced_list.text;
}

/// What a client answers: cgame's, ui's, @, the others', and their number in
/// a checksum of them all
export fn FS_ReferencedPakPureChecksums() [*:0]const u8 {
    const info = &referenced_pure;
    info.clear();
    var checksum = checksum_feed;
    var n: c_int = 0;
    for ([_]c_int{ c.FS_CGAME_REF, c.FS_UI_REF, c.FS_GENERAL_REF }) |flag| {
        if (flag == c.FS_GENERAL_REF) info.add("@ ");
        var it = packs();
        while (it.next()) |pack| {
            if (pack.referenced & flag == 0) continue;
            info.addNumber(pack.pure_checksum);
            if (flag != c.FS_GENERAL_REF) break;
            checksum ^= pack.pure_checksum;
            n += 1;
        }
        // a file from a folder was used (see above)
        if (fake_checksum != 0) info.addNumber(fake_checksum);
    }
    info.addNumber(checksum ^ n);
    return &info.text;
}

/// Flags 0 are all
export fn FS_ClearPakReferences(flags: c_int) void {
    var it = packs();
    while (it.next()) |pack| pack.referenced &= if (flags == 0) 0 else ~flags;
}

/// Reads numbers into sums and returns how many
fn parseSums(text: [*c]const u8, sums: *[max_paks]c_int) usize {
    c.Cmd_TokenizeString(text);
    const n: usize = cast(usize, @min(c.Cmd_Argc(), max_paks));
    for (sums[0..n], 0..) |*sum, i| sum.* = c.atoi(c.Cmd_Argv(cast(c_int, i)));
    return n;
}

/// The only pk3 files to load from now on, by a pure server; all if empty
export fn FS_PureServerSetLoadedPaks(sums: [*c]const u8, names: [*c]const u8) void {
    _ = names; // checksums do
    num_server_paks = parseSums(sums, &server_paks);
    if (num_server_paks != 0) {
        Com_DPrintf("Connected to a pure server.\n");
    } else if (reordered) {
        Com_DPrintf("FS search reorder is required\n");
        FS_Restart(checksum_feed);
    }
}

/// The pk3 files the server uses, to find out what is missing
export fn FS_PureServerSetReferencedPaks(sums: [*c]const u8, names: [*c]const u8) void {
    const n = parseSums(sums, &referenced_paks);
    for (&referenced_names) |*name| {
        if (name.*) |s| c.Z_Free(s);
        name.* = null;
    }
    num_referenced = 0;
    if (names == null or names[0] == 0) return;
    c.Cmd_TokenizeString(names);
    num_referenced = @min(n, cast(usize, c.Cmd_Argc()));
    for (referenced_names[0..num_referenced], 0..) |*name, i| name.* = @ptrCast(c.CopyString(c.Cmd_Argv(cast(c_int, i))));
}

/// One of the pk3 files that are sold, which aren't downloaded
export fn FS_idPak(pak: [*:0]const u8, base: [*:0]const u8) c.qboolean {
    for (0..c.NUM_ID_PAKS) |i| {
        if (order(pak, va("%s/pak%d", base, cast(c_int, i))) == .eq) return c.qtrue;
    }
    return c.qfalse;
}

export fn FS_CheckDirTraversal(dir: [*:0]const u8) c.qboolean {
    return @intFromBool(contains(dir, "../") or contains(dir, "..\\"));
}

/// The server's pk3 files that aren't here: to download, as
/// @remotename@localname and so on, or to read, a line each.  Whether there
/// are any.
export fn FS_ComparePaks(needed: [*c]u8, size: c_int, dlstring: c.qboolean) c.qboolean {
    if (num_referenced == 0) return c.qfalse;
    needed[0] = 0;
    for (referenced_names[0..num_referenced], referenced_paks[0..num_referenced]) |maybe, sum| {
        const name = maybe.?;
        if (FS_idPak(name, c.BASEGAME) != 0 or FS_idPak(name, "missionpack") != 0) continue;
        // nothing outside the game's folders, nor, by an @, which ends a name
        // in the list, anything that isn't a pk3
        if (FS_CheckDirTraversal(name) != 0 or contains(name, "@")) {
            Com_Printf("WARNING: Invalid download name %s\n", name);
            continue;
        }
        if (name[0] == 0 or havePack(sum)) continue;

        const there = FS_SV_FileExists(va("%s.pk3", name)) != 0;
        if (dlstring == 0) {
            c.Q_strcat(needed, size, name);
            c.Q_strcat(needed, size, ".pk3");
            if (there) c.Q_strcat(needed, size, " (local file exists with wrong checksum)");
            c.Q_strcat(needed, size, "\n");
            continue;
        }
        const before = c.strlen(needed);
        for ([_][*c]const u8{ "@", name, ".pk3", "@", name }) |s| c.Q_strcat(needed, size, s);
        // another name if this one is taken
        c.Q_strcat(needed, size, if (there) va(".%08x.pk3", sum) else ".pk3");
        // not one that may have been cut off, which could be any file
        if (size - 1 <= cast(i64, c.strlen(needed))) {
            needed[before] = 0;
            break;
        }
    }
    return @intFromBool(needed[0] != 0);
}

fn havePack(sum: c_int) bool {
    var it = packs();
    while (it.next()) |pack| {
        if (pack.checksum == sum) return true;
    }
    return false;
}
