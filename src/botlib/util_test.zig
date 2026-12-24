//! The bot library's helpers (crc.zig, memory.zig, libvar.zig, log.zig,
//! lstruct.zig) vs. the C they replaced (code/botlib/l_crc.c, l_memory.c,
//! l_libvar.c, l_log.c, l_struct.c, renamed ref_* through
//! test/botutil_ref_*.c).  Each side has its own variables and log file, and
//! the engine's memory and printing are logged stubs (test/botutil_ref.c).
//! A scenario runs on one side and then the other: what the calls return,
//! print, allocate, give back and write must be the same.
//!
//! BOT_UTIL_RUNS (300) scenarios of each kind from BOT_UTIL_SEED, of
//! BOT_UTIL_OPS (200) calls each.  BOT_UTIL_ONLY=crc|memory|libvar|log|struct
//! runs one kind; BOT_UTIL_CONLY runs only the C, for a sanitizer to watch.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("botlib_c");
comptime {
    _ = @import("crc.zig");
    _ = @import("memory.zig");
    _ = @import("libvar.zig");
    _ = @import("log.zig");
    _ = @import("lstruct.zig");
    _ = @import("script.zig");
    _ = @import("precomp.zig");
}

const gpa = std.testing.allocator;
const Rng = std.Random;

extern fn u_start() void;
extern fn u_log(fmt: [*:0]const u8, ...) void;
extern fn u_log_text(len: *usize) [*]const u8;
extern fn u_log_clear() void;
extern fn u_side(side: c_int) void;
extern fn u_blocks() c_long;
extern fn u_available(n: c_int) void;
extern fn u_hunk_clear() void;
extern fn u_set_time(t: f32) void;
extern fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern fn rmdir(path: [*:0]const u8) c_int;
extern fn unlink(path: [*:0]const u8) c_int;
extern fn access(path: [*:0]const u8, mode: c_int) c_int;
extern fn tmpfile() ?*c.FILE;

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [8192]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, fmt ++ "\n", args, 0) catch return;
    u_log("%s", s.ptr);
}

fn envNum(name: [*:0]const u8, default: usize) usize {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(v), 0) catch default;
}

fn bits(f: f32) u32 {
    return @bitCast(f);
}

/// One side: the C (prefix "ref_") or the Zig ("")
fn Side(comptime p: []const u8) type {
    return struct {
        fn f(comptime name: []const u8, comptime T: type) T {
            return @extern(T, .{ .name = p ++ name });
        }
        const crcInit = f("CRC_Init", *const fn (*c_ushort) callconv(.c) void);
        const crcByte = f("CRC_ProcessByte", *const fn (*c_ushort, u8) callconv(.c) void);
        const crcValue = f("CRC_Value", *const fn (c_ushort) callconv(.c) c_ushort);
        const crcString = f("CRC_ProcessString", *const fn ([*c]const u8, c_int) callconv(.c) c_ushort);
        const crcContinue = f("CRC_ContinueProcessString", *const fn (*c_ushort, [*c]const u8, c_int) callconv(.c) void);

        const getMemory = f("GetMemory", *const fn (c_ulong) callconv(.c) ?*anyopaque);
        const getCleared = f("GetClearedMemory", *const fn (c_ulong) callconv(.c) ?*anyopaque);
        const getHunk = f("GetHunkMemory", *const fn (c_ulong) callconv(.c) ?*anyopaque);
        const getClearedHunk = f("GetClearedHunkMemory", *const fn (c_ulong) callconv(.c) ?*anyopaque);
        const freeMemory = f("FreeMemory", *const fn (?*anyopaque) callconv(.c) void);
        const availableMemory = f("AvailableMemory", *const fn () callconv(.c) c_int);
        const printUsed = f("PrintUsedMemorySize", *const fn () callconv(.c) void);
        const printLabels = f("PrintMemoryLabels", *const fn () callconv(.c) void);

        const libvarlist = f("libvarlist", *?*c.libvar_t);
        const stringValue = f("LibVarStringValue", *const fn ([*c]const u8) callconv(.c) f32);
        const deAllocAll = f("LibVarDeAllocAll", *const fn () callconv(.c) void);
        const get = f("LibVarGet", *const fn ([*c]const u8) callconv(.c) ?*c.libvar_t);
        const getString = f("LibVarGetString", *const fn ([*c]const u8) callconv(.c) [*c]u8);
        const getValue = f("LibVarGetValue", *const fn ([*c]const u8) callconv(.c) f32);
        const libVar = f("LibVar", *const fn ([*c]const u8, [*c]const u8) callconv(.c) *c.libvar_t);
        const string = f("LibVarString", *const fn ([*c]const u8, [*c]const u8) callconv(.c) [*c]u8);
        const value = f("LibVarValue", *const fn ([*c]const u8, [*c]const u8) callconv(.c) f32);
        const set = f("LibVarSet", *const fn ([*c]const u8, [*c]const u8) callconv(.c) void);
        const changed = f("LibVarChanged", *const fn ([*c]const u8) callconv(.c) c_int);
        const setNotModified = f("LibVarSetNotModified", *const fn ([*c]const u8) callconv(.c) void);

        const logOpen = f("Log_Open", *const fn ([*c]const u8) callconv(.c) void);
        const logClose = f("Log_Close", *const fn () callconv(.c) void);
        const logShutdown = f("Log_Shutdown", *const fn () callconv(.c) void);
        const logWrite = f("Log_Write", *const fn ([*c]const u8, ...) callconv(.c) void);
        const logStamped = f("Log_WriteTimeStamped", *const fn ([*c]const u8, ...) callconv(.c) void);
        const logFile = f("Log_FilePointer", *const fn () callconv(.c) ?*c.FILE);
        const logFlush = f("Log_Flush", *const fn () callconv(.c) void);

        const readStructure = f("ReadStructure", *const fn (*c.source_t, *c.structdef_t, [*c]u8) callconv(.c) c_int);
        const writeStructure = f("WriteStructure", *const fn (*c.FILE, *c.structdef_t, [*c]u8) callconv(.c) c_int);
        const writeIndent = f("WriteIndent", *const fn (*c.FILE, c_int) callconv(.c) c_int);
        const writeFloat = f("WriteFloat", *const fn (*c.FILE, f32) callconv(.c) c_int);
    };
}
const C = Side("ref_");
const Z = Side("");

var stats: struct { scenarios: usize = 0, lines: usize = 0 } = .{};

/// The scenario on the C, then on the Zig: the same log and the same blocks
/// left
fn both(label: []const u8, seed: u64, comptime body: anytype) !void {
    var logs: [2][]u8 = .{ &.{}, &.{} };
    var blocks: [2]c_long = .{ 0, 0 };
    const conly = std.c.getenv("BOT_UTIL_CONLY") != null;
    inline for (.{ C, Z }, 0..) |S, side| run: {
        if (side == 1 and conly) break :run;
        u_side(side);
        u_log_clear();
        const before = u_blocks();
        var prng = std.Random.DefaultPrng.init(seed);
        body(S, prng.random());
        blocks[side] = u_blocks() - before;
        var len: usize = 0;
        const text = u_log_text(&len);
        logs[side] = try gpa.dupe(u8, text[0..len]);
    }
    defer for (logs) |l| gpa.free(l);
    if (conly) return;
    stats.scenarios += 1;
    stats.lines += std.mem.count(u8, logs[0], "\n");
    if (!std.mem.eql(u8, logs[0], logs[1])) {
        var line: usize = 1;
        var i: usize = 0;
        while (i < @min(logs[0].len, logs[1].len) and logs[0][i] == logs[1][i]) : (i += 1) {
            if (logs[0][i] == '\n') line += 1;
        }
        const a0 = if (std.mem.lastIndexOfScalar(u8, logs[0][0..i], '\n')) |k| k + 1 else 0;
        const e0 = std.mem.indexOfScalarPos(u8, logs[0], i, '\n') orelse logs[0].len;
        const e1 = std.mem.indexOfScalarPos(u8, logs[1], i, '\n') orelse logs[1].len;
        std.debug.print("{s} (seed {d}): the sides differ at line {d}:\n  c:   {s}\n  zig: {s}\n", .{ label, seed, line, logs[0][a0..e0], logs[1][a0..e1] });
        if (std.c.getenv("BOT_UTIL_DUMP")) |dir| dump(std.mem.span(dir), logs);
        return error.Differ;
    }
    if (blocks[0] != blocks[1] or blocks[0] != 0) {
        std.debug.print("{s} (seed {d}): blocks left: c {d}, zig {d}\n", .{ label, seed, blocks[0], blocks[1] });
        return error.Differ;
    }
}

fn dump(dir: []const u8, logs: [2][]u8) void {
    for (logs, [_][]const u8{ "c.log", "zig.log" }) |l, name| {
        var path: [1024]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&path, "{s}/{s}", .{ dir, name }, 0) catch return;
        const fp = c.fopen(p.ptr, "wb") orelse return;
        _ = c.fwrite(l.ptr, 1, l.len, fp);
        _ = c.fclose(fp);
    }
}

// ---- CRC ----

fn randBytes(r: Rng, buf: []u8) []u8 {
    const n = switch (r.uintLessThan(u32, 4)) {
        0 => 0,
        1 => r.uintLessThan(usize, 8),
        else => r.uintLessThan(usize, buf.len),
    };
    for (buf[0..n]) |*b| b.* = if (r.boolean()) r.int(u8) else r.intRangeAtMost(u8, 0x80, 0xff);
    return buf[0..n];
}

fn crcBody(comptime S: type, r: Rng) void {
    var buf: [600]u8 = undefined;
    for (0..envNum("BOT_UTIL_OPS", 200)) |_| {
        const b = randBytes(r, &buf);
        const len: c_int = cast(c_int, b.len);
        log("string {d}: {x}", .{ b.len, S.crcString(b.ptr, len) });
        var v: c_ushort = r.int(u16);
        S.crcInit(&v);
        for (b) |x| S.crcByte(&v, x);
        log("bytes: {x}", .{S.crcValue(v)});
        var w: c_ushort = r.int(u16);
        S.crcContinue(&w, b.ptr, len);
        log("continued: {x} {x}", .{ w, S.crcValue(r.int(u16)) });
    }
}

// ---- memory ----

/// the id the block has in front (an unsigned long; the rest of the 8
/// bytes are the engine's)
fn idBefore(p: *anyopaque) c_ulong {
    const b: [*]const u8 = @ptrCast(p);
    return std.mem.readInt(c_ulong, (b - @sizeOf(c_ulong))[0..@sizeOf(c_ulong)], .little);
}

fn memSize(r: Rng) c_ulong {
    return switch (r.uintLessThan(u32, 8)) {
        0 => r.uintLessThan(c_ulong, 4),
        1, 2, 3 => r.uintLessThan(c_ulong, 300),
        4 => r.uintLessThan(c_ulong, 5000),
        5 => if (r.boolean()) (1 << 20) - 12 + r.uintLessThan(c_ulong, 8) else 0x7fffffff - 12 + r.uintLessThan(c_ulong, 16),
        6 => if (@bitSizeOf(c_ulong) == 64) (@as(c_ulong, 1) << 32) - 8 + r.uintLessThan(c_ulong, 24) else std.math.maxInt(c_ulong) - r.uintLessThan(c_ulong, 16),
        else => std.math.maxInt(c_ulong) - r.uintLessThan(c_ulong, 16),
    };
}

fn memoryBody(comptime S: type, r: Rng) void {
    var held: [64]?*anyopaque = @splat(null);
    var hunk: [64]bool = @splat(false);
    var sizes: [64]c_ulong = @splat(0);
    for (0..envNum("BOT_UTIL_OPS", 200)) |_| {
        const slot = r.uintLessThan(usize, held.len);
        switch (r.uintLessThan(u32, 9)) {
            0...4 => |k| {
                if (held[slot]) |p| if (!hunk[slot]) S.freeMemory(p);
                const size = memSize(r);
                const kind: u32 = cast(u32, k % 4);
                const p = switch (kind) {
                    0 => S.getMemory(size),
                    1 => S.getCleared(size),
                    2 => S.getHunk(size),
                    else => S.getClearedHunk(size),
                };
                held[slot] = p;
                hunk[slot] = 2 <= kind;
                sizes[slot] = size;
                if (p) |q| {
                    const m: [*]u8 = @ptrCast(q);
                    // what was cleared is 0; the rest written now
                    const n: usize = cast(usize, @min(size, 300));
                    log("get {d} {d}: id {x} cleared {}", .{ kind, size, idBefore(q), kind % 2 == 0 or std.mem.allEqual(u8, m[0..n], 0) });
                    if (kind % 2 == 0) @memset(m[0..n], 0x33);
                } else log("get {d} {d}: none", .{ kind, size });
            },
            5 => {
                if (held[slot]) |p| {
                    S.freeMemory(p);
                    log("freed {d}", .{slot});
                    if (hunk[slot] and 0 < sizes[slot]) {
                        const m: [*]u8 = @ptrCast(p);
                        log("hunk kept {x}", .{m[0]});
                    }
                    held[slot] = null;
                } else {
                    S.freeMemory(null);
                    log("freed none", .{});
                }
            },
            6 => {
                u_available(r.intRangeAtMost(c_int, -5, 1 << 24));
                log("available {d}", .{S.availableMemory()});
            },
            7 => {
                S.printUsed();
                S.printLabels();
            },
            else => {},
        }
    }
    for (held, hunk) |p, h| if (p) |q| if (!h) S.freeMemory(q);
    u_hunk_clear();
}

// ---- variables ----

const varNames = [_][:0]const u8{ "a", "A", "log", "LOG", "maxclients", "x1", "", "bot_developer", "a.b", "long_name_of_a_variable" };

fn randValue(r: Rng, buf: []u8) [:0]u8 {
    const alphabet = "0123456789.x- \x80+e";
    const n = switch (r.uintLessThan(u32, 6)) {
        0 => r.uintLessThan(usize, 3),
        1, 2, 3 => r.uintLessThan(usize, 12),
        4 => 20 + r.uintLessThan(usize, 25),
        else => blk: {
            // many decimals
            buf[0] = '0';
            buf[1] = '.';
            const k = 30 + r.uintLessThan(usize, 20);
            for (buf[2 .. 2 + k]) |*b| b.* = '0' + r.uintLessThan(u8, 10);
            buf[2 + k] = 0;
            break :blk 0;
        },
    };
    if (n == 0 and buf[0] == '0' and buf[1] == '.') return buf[0..std.mem.indexOfScalar(u8, buf, 0).? :0];
    for (buf[0..n]) |*b| b.* = if (r.uintLessThan(u32, 4) == 0) alphabet[r.uintLessThan(usize, alphabet.len)] else '0' + r.uintLessThan(u8, 10);
    if (0 < n and r.uintLessThan(u32, 6) == 0) buf[n - 1] = '.';
    buf[n] = 0;
    return buf[0..n :0];
}

fn logVar(what: []const u8, v: ?*c.libvar_t) void {
    const x = v orelse return log("{s}: none", .{what});
    log("{s}: '{s}' '{s}' {x} {d} {d}", .{ what, std.mem.span(x.name), std.mem.span(x.string), bits(x.value), x.modified, x.flags });
}

fn libvarBody(comptime S: type, r: Rng) void {
    var buf: [128]u8 = @splat(0); // (randValue looks at what is there)
    for (0..envNum("BOT_UTIL_OPS", 200)) |_| {
        const name = varNames[r.uintLessThan(usize, varNames.len)].ptr;
        const value = randValue(r, &buf).ptr;
        switch (r.uintLessThan(u32, 12)) {
            0 => logVar("libvar", S.libVar(name, value)),
            1 => log("string '{s}'", .{std.mem.span(S.string(name, value))}),
            2 => log("value {x}", .{bits(S.value(name, value))}),
            3 => S.set(name, value),
            4 => logVar("get", S.get(name)),
            5 => log("get string '{s}'", .{std.mem.span(S.getString(name))}),
            6 => log("get value {x}", .{bits(S.getValue(name))}),
            7 => log("changed {d}", .{S.changed(name)}),
            8 => S.setNotModified(name),
            9 => if (r.uintLessThan(u32, 10) == 0) S.deAllocAll(),
            else => log("string value '{s}': {x}", .{ std.mem.span(value), bits(S.stringValue(value)) }),
        }
    }
    var v = S.libvarlist.*;
    while (v) |x| : (v = x.next) logVar("listed", x);
    S.deAllocAll();
    log("list {}", .{S.libvarlist.* == null});
}

// ---- the log file ----

var tmpdir: [256:0]u8 = @splat(0);
var longname: [1300:0]u8 = @splat(0);

/// a folder for the log files, and in it a path of more than 1024
/// characters (folders 200 long)
fn makeFolders() !void {
    const t = "/tmp/botutil-XXXXXX";
    @memcpy(tmpdir[0..t.len], t);
    _ = mkdtemp(&tmpdir) orelse return error.NoTemp;
    var at: usize = std.mem.indexOfScalar(u8, &tmpdir, 0).?;
    @memcpy(longname[0..at], tmpdir[0..at]);
    for (0..6) |_| {
        longname[at] = '/';
        @memset(longname[at + 1 .. at + 201], 'd');
        at += 201;
        longname[at] = 0;
        if (mkdir(&longname, 0o700) != 0) return error.NoFolder;
    }
    const f = "/botlib.log";
    @memcpy(longname[at .. at + f.len], f);
    longname[at + f.len] = 0;
}

fn removeFolders() void {
    _ = unlink(&longname);
    var at = std.mem.indexOfScalar(u8, &longname, 0).?;
    while (true) {
        at = std.mem.lastIndexOfScalar(u8, longname[0..at], '/') orelse break;
        longname[at] = 0;
        if (at <= std.mem.indexOfScalar(u8, &tmpdir, 0).?) break;
        _ = rmdir(&longname);
    }
    for (logFiles()) |p| _ = unlink(p);
    _ = rmdir(&tmpdir);
}

var pathbufs: [3][300:0]u8 = undefined;
fn logFiles() [3][*:0]const u8 {
    const names = [_][]const u8{ "/a.log", "/b.log", "/nothere/c.log" };
    var out: [3][*:0]const u8 = undefined;
    for (names, 0..) |n, i| {
        const p = std.fmt.bufPrintSentinel(&pathbufs[i], "{s}{s}", .{ std.mem.sliceTo(&tmpdir, 0), n }, 0) catch unreachable;
        out[i] = p.ptr;
    }
    return out;
}

fn fileHash(path: [*:0]const u8) void {
    const fp = c.fopen(path, "rb") orelse return log("file: none", .{});
    defer _ = c.fclose(fp);
    var buf: [1 << 16]u8 = undefined;
    const n = c.fread(&buf, 1, buf.len, fp);
    log("file {d} {x}: {s}", .{ n, std.hash.Wyhash.hash(0, buf[0..n]), buf[0..@min(n, 200)] });
}

fn logBody(comptime S: type, r: Rng) void {
    const files = logFiles();
    for (files) |p| _ = unlink(p);
    _ = unlink(&longname);
    // (or left at its default)
    switch (r.uintLessThan(u32, 6)) {
        0 => S.set("log", "0"),
        1 => {},
        else => S.set("log", "1"),
    }
    const devfull = access("/dev/full", 2) == 0;
    for (0..envNum("BOT_UTIL_OPS", 200) / 4) |_| {
        switch (r.uintLessThan(u32, 12)) {
            0 => {
                const name: [*c]const u8 = switch (r.uintLessThan(u32, 8)) {
                    0 => null,
                    1 => "",
                    2 => &longname,
                    3 => if (devfull) "/dev/full" else files[2],
                    else => files[r.uintLessThan(usize, 3)],
                };
                S.logOpen(name);
            },
            1 => S.logClose(),
            2 => if (r.uintLessThan(u32, 4) == 0) S.logShutdown(),
            3, 4 => S.logWrite("write %d %s %.3f\n", r.int(c_int), "text", @as(f64, r.float(f32) * 1000)),
            5 => {
                u_set_time(r.float(f32) * 10000);
                S.logStamped("stamped %d", r.intRangeAtMost(c_int, -5, 5));
            },
            6 => S.logFlush(),
            7 => log("file pointer {}", .{S.logFile() != null}),
            8 => if (S.logFile()) |fp| {
                _ = c.fprintf(fp, "through the pointer %d\n", r.int(c_int));
            },
            9 => S.set("log", if (r.boolean()) "0" else "1"),
            else => {},
        }
    }
    S.logShutdown();
    for (files[0..2]) |p| fileHash(p);
    fileHash(&longname);
    S.deAllocAll();
}

// ---- structures ----

const MAXFIELDS = 7;
const Def = struct {
    fields: [MAXFIELDS + 1]c.fielddef_t,
    def: c.structdef_t,
    names: [MAXFIELDS][4:0]u8,
};
var defs: [4]Def = undefined;
/// a sub structure without its definition
var nosub = false;

/// a structure of a few fields, some of them structures (defs[at..])
fn makeDef(r: Rng, at: usize) *c.structdef_t {
    const d = &defs[at];
    const n = r.intRangeAtMost(usize, 1, MAXFIELDS);
    var offset: c_int = 0;
    for (0..n) |i| {
        const fd = &d.fields[i];
        fd.* = std.mem.zeroes(c.fielddef_t);
        d.names[i] = .{ 'f', '0' + cast(u8, i), 0, 0 };
        if (r.uintLessThan(u32, 8) == 0) d.names[i][2] = 'x';
        fd.name = &d.names[i];
        var t: c_int = switch (r.uintLessThan(u32, 9)) {
            0, 1 => c.FT_CHAR,
            2, 3 => c.FT_INT,
            4, 5 => c.FT_FLOAT,
            6, 7 => c.FT_STRING,
            else => if (at + 1 < defs.len) c.FT_STRUCT else c.FT_INT,
        };
        var size: c_int = switch (t) {
            c.FT_CHAR => 1,
            c.FT_STRING => c.MAX_STRINGFIELD,
            else => 4,
        };
        if (t == c.FT_STRUCT) {
            // (now and then one with no definition: read, not written)
            if (r.uintLessThan(u32, 12) == 0) {
                nosub = true;
            } else {
                fd.substruct = makeDef(r, at + 1);
                size = fd.substruct.*.size;
            }
        }
        if (t != c.FT_CHAR and t != c.FT_STRING) offset = (offset + 3) & ~@as(c_int, 3);
        fd.offset = offset;
        fd.maxarray = 1;
        if (r.uintLessThan(u32, 3) == 0) {
            t |= c.FT_ARRAY;
            fd.maxarray = r.intRangeAtMost(c_int, 1, 4);
        }
        if (r.uintLessThan(u32, 3) == 0) {
            t |= c.FT_BOUNDED;
            const lims = [_]f32{ -1e10, -70000, -1000, -5, 0, 3, 100, 200, 70000, 1e10 };
            fd.floatmin = lims[r.uintLessThan(usize, lims.len)];
            fd.floatmax = lims[r.uintLessThan(usize, lims.len)];
        }
        if (r.uintLessThan(u32, 4) == 0) t |= c.FT_UNSIGNED;
        fd.type = t;
        offset += size * fd.maxarray;
    }
    d.fields[n] = std.mem.zeroes(c.fielddef_t);
    d.def = .{ .size = (offset + 3) & ~@as(c_int, 3), .fields = &d.fields };
    return &d.def;
}

const Text = struct {
    buf: [8192]u8 = undefined,
    len: usize = 0,
    fn add(t: *Text, s: []const u8) void {
        if (t.buf.len - 1 < t.len + s.len) return;
        @memcpy(t.buf[t.len..][0..s.len], s);
        t.len += s.len;
    }
    fn print(t: *Text, comptime fmt: []const u8, args: anytype) void {
        var b: [256]u8 = undefined;
        t.add(std.fmt.bufPrint(&b, fmt, args) catch return);
    }
};

fn numberText(t: *Text, r: Rng) void {
    const ints = [_]i64{ 0, 1, -1, 3, 127, 128, -128, -129, 255, 256, 32767, 32768, -32768, -32769, 65535, 65536, 100, 200, 1 << 31, 1 << 40, -(1 << 33) };
    switch (r.uintLessThan(u32, 8)) {
        0, 1, 2 => t.print(" {d}", .{ints[r.uintLessThan(usize, ints.len)]}),
        3 => t.print(" {d}", .{r.intRangeAtMost(i32, -100000, 100000)}),
        4 => t.print(" {d:.3}", .{(r.float(f32) - 0.5) * 2000}),
        5 => t.print(" 0x{x}", .{r.intRangeAtMost(u32, 0, 0x2ffff)}),
        6 => t.print(" {d}.5", .{ints[r.uintLessThan(usize, ints.len)]}),
        else => t.print(" {e}", .{(r.float(f32) - 0.5) * 1e12}),
    }
}

fn valueText(t: *Text, r: Rng, fd: *const c.fielddef_t, depth: usize) void {
    if (r.uintLessThan(u32, 25) == 0) {
        const odd = [_][]const u8{ " +", " \"s\"", " 'q'", " -", " - -3", " }", " ,", " name", "" };
        return t.add(odd[r.uintLessThan(usize, odd.len)]);
    }
    switch (fd.type & c.FT_TYPE) {
        c.FT_CHAR => switch (r.uintLessThan(u32, 4)) {
            0 => t.print(" '{c}'", .{r.intRangeAtMost(u8, 'a', 'z')}),
            else => numberText(t, r),
        },
        c.FT_INT, c.FT_FLOAT => numberText(t, r),
        c.FT_STRING => {
            t.add(" \"");
            const n = if (r.uintLessThan(u32, 5) == 0) r.intRangeAtMost(usize, 75, 100) else r.uintLessThan(usize, 12);
            for (0..n) |_| t.add(&.{r.intRangeAtMost(u8, 'a', 'z')});
            t.add("\"");
        },
        c.FT_STRUCT => if (fd.substruct != null) structText(t, r, fd.substruct, depth + 1) else t.add(" { f0 1 }"),
        else => {},
    }
}

fn structText(t: *Text, r: Rng, def: *const c.structdef_t, depth: usize) void {
    if (r.uintLessThan(u32, 30) != 0) t.add(" {");
    var nf: usize = 0;
    while (def.fields[nf].name != null) nf += 1;
    for (0..r.uintLessThan(usize, nf + 3)) |_| {
        if (r.uintLessThan(u32, 30) == 0) {
            t.add(" nofield");
        } else {
            const fd: *const c.fielddef_t = @ptrCast(&def.fields[r.uintLessThan(usize, nf)]);
            t.print(" {s}", .{std.mem.span(fd.name)});
            if (fd.type & c.FT_ARRAY != 0) {
                t.add(" {");
                const k = r.uintLessThan(usize, cast(usize, fd.maxarray) + 2);
                for (0..k) |i| {
                    if (0 < i) t.add(if (r.uintLessThan(u32, 20) == 0) " ;" else " ,");
                    valueText(t, r, fd, depth);
                }
                if (r.uintLessThan(u32, 15) != 0) t.add(" }");
            } else valueText(t, r, fd, depth);
        }
    }
    if (r.uintLessThan(u32, 20) != 0) t.add(" }");
}

fn readFile(fp: *c.FILE) void {
    _ = c.fflush(fp);
    c.rewind(fp);
    var buf: [1 << 15]u8 = undefined;
    const n = c.fread(&buf, 1, buf.len, fp);
    log("written {d} {x}:\n{s}", .{ n, std.hash.Wyhash.hash(0, buf[0..n]), buf[0..@min(n, 400)] });
}

var data: [1 << 20]u8 = undefined;

fn structBody(comptime S: type, r: Rng) void {
    for (0..envNum("BOT_UTIL_OPS", 200) / 10) |_| {
        nosub = false;
        const def = makeDef(r, 0);
        if (data.len - 4096 < def.size) continue;
        var t: Text = .{};
        structText(&t, r, def, 0);
        t.buf[t.len] = 0;
        log("text:{s}", .{t.buf[0..t.len]});
        @memset(data[0 .. cast(usize, def.size) + 4096], 0xc3);
        const source = c.LoadSourceMemory(&t.buf, cast(c_int, t.len), @constCast("struct.c"));
        log("read: {d} {x}", .{ S.readStructure(source, def, &data), std.hash.Wyhash.hash(0, data[0..cast(usize, def.size)]) });
        c.FreeSource(source);
        // written: what was read, or bytes of all kinds (strings ended, and
        // zeros after)
        if (r.boolean()) {
            for (data[0..cast(usize, def.size)]) |*b| b.* = if (r.boolean()) r.int(u8) else r.intRangeAtMost(u8, 'a', 'z');
            var i: usize = 79;
            while (i < def.size) : (i += 37) data[i] = 0;
        }
        @memset(data[cast(usize, def.size)..][0..4096], 0);
        if (nosub) continue;
        const fp = tmpfile() orelse return;
        log("write: {d}", .{S.writeStructure(fp, def, &data)});
        log("indent: {d}", .{S.writeIndent(fp, r.intRangeAtMost(c_int, -1, 3))});
        const floats = [_]f32{ 0, -0.0, 1, 10, 100, 0.5, 1e-7, 123456.789, 1e30, -3.25, std.math.inf(f32), std.math.nan(f32) };
        for (0..3) |_| log("float: {d}", .{S.writeFloat(fp, if (r.boolean()) floats[r.uintLessThan(usize, floats.len)] else @bitCast(r.int(u32)))});
        readFile(fp);
        _ = c.fclose(fp);
    }
}

// ---- the runs ----

fn wanted(name: []const u8) bool {
    const only = std.c.getenv("BOT_UTIL_ONLY") orelse return true;
    return std.mem.eql(u8, std.mem.span(only), name);
}

test "the bot library's helpers" {
    u_start();
    try makeFolders();
    defer removeFolders();
    const runs = envNum("BOT_UTIL_RUNS", 300);
    const seed0: u64 = envNum("BOT_UTIL_SEED", 1);
    for (0..runs) |i| {
        const seed = seed0 *% 0x9e3779b97f4a7c15 +% i;
        if (wanted("crc")) try both("crc", seed, crcBody);
        if (wanted("memory")) try both("memory", seed, memoryBody);
        if (wanted("libvar")) try both("libvar", seed, libvarBody);
        if (wanted("log")) try both("log", seed, logBody);
        if (wanted("struct")) try both("struct", seed, structBody);
    }
    std.debug.print("helpers: {d} scenarios the same, {d} lines\n", .{ stats.scenarios, stats.lines });
}
