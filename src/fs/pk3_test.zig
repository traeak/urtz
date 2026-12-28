//! src/fs/pk3.zig vs. code/qcommon/unzip.c, the reader it replaced.
//!
//! Archives are made here (stored and deflated entries, data descriptors,
//! a stub before the archive, comments, extra fields, long names, names
//! with a NUL, empty files, big ones), then damaged at random.  For each,
//! both readers list the entries as files.c did (names, CRCs and sizes
//! decide the pure checksums), open each entry and read it in odd-sized
//! pieces.  An intact archive must read back exactly what went in; a
//! damaged one must give the same list and the same verdict on each local
//! header (pk3.zig refuses a few more: encrypted entries, data past the end
//! of the file, stored entries whose two sizes differ), and when both
//! readers decompress an entry to its full size they must agree.  The two
//! inflaters differ on some invalid data (zlib 1.1.3 checks less), which is
//! counted, not failed.
//!
//! PK3_CORPUS=dir also compares every dir/*.pk3 (UrT's, say) whole, and
//! damages the smaller ones.
const std = @import("std");
const cast = @import("cast").cast;
const pk3 = @import("pk3.zig");
const flate = std.compress.flate;
const testing = std.testing;
const gpa = testing.allocator;

// ---- the reference: unzip.c -------------------------------------------------

const RefGlobal = extern struct { number_entry: c_ulong, size_comment: c_ulong };
const RefInfo = extern struct {
    version: c_ulong,
    version_needed: c_ulong,
    flag: c_ulong,
    compression_method: c_ulong,
    dosDate: c_ulong,
    crc: c_ulong,
    compressed_size: c_ulong,
    uncompressed_size: c_ulong,
    size_filename: c_ulong,
    size_file_extra: c_ulong,
    size_file_comment: c_ulong,
    disk_num_start: c_ulong,
    internal_fa: c_ulong,
    external_fa: c_ulong,
    tmu_date: [6]c_uint,
};
const Unz = *opaque {};
extern fn unzOpen(path: [*:0]const u8) ?Unz;
extern fn unzClose(f: Unz) c_int;
extern fn unzGetGlobalInfo(f: Unz, gi: *RefGlobal) c_int;
extern fn unzGoToFirstFile(f: Unz) c_int;
extern fn unzGoToNextFile(f: Unz) c_int;
extern fn unzGetCurrentFileInfo(f: Unz, info: *RefInfo, name: [*]u8, name_size: c_ulong, extra: ?*anyopaque, extra_size: c_ulong, comment: ?[*]u8, comment_size: c_ulong) c_int;
extern fn unzGetCurrentFileInfoPosition(f: Unz, pos: *c_ulong) c_int;
extern fn unzSetCurrentFileInfoPosition(f: Unz, pos: c_ulong) c_int;
extern fn unzOpenCurrentFile(f: Unz) c_int;
extern fn unzReadCurrentFile(f: Unz, buf: [*]u8, len: c_uint) c_int;
extern fn unztell(f: Unz) c_long;
extern fn unzCloseCurrentFile(f: Unz) c_int;

const RefEntry = struct { name: [256]u8, name_len: usize, info: RefInfo, pos: c_ulong };

/// files.c's FS_LoadZipFile loop over unzip.c.
fn refList(path: [*:0]const u8, out: *std.ArrayList(RefEntry)) !?Unz {
    const uf = unzOpen(path) orelse return null;
    var gi: RefGlobal = undefined;
    try testing.expectEqual(0, unzGetGlobalInfo(uf, &gi));
    _ = unzGoToFirstFile(uf);
    var i: c_ulong = 0;
    while (i < gi.number_entry) : (i += 1) {
        var e: RefEntry = undefined;
        if (unzGetCurrentFileInfo(uf, &e.info, &e.name, e.name.len, null, 0, null, 0) != 0) break;
        e.name_len = std.mem.indexOfScalar(u8, &e.name, 0) orelse e.name.len;
        _ = unzGetCurrentFileInfoPosition(uf, &e.pos);
        try out.append(gpa, e);
        _ = unzGoToNextFile(uf);
    }
    return uf;
}

const Outcome = struct {
    /// read to the full size with no error
    ok: bool,
    data: []u8,
};

/// Reads an entry in pieces of the sizes in `steps` (cycled), checking that
/// tell() follows.  `data` is owned by the caller.
fn readRef(uf: Unz, e: RefEntry, steps: []const usize) !Outcome {
    _ = unzSetCurrentFileInfoPosition(uf, e.pos);
    if (unzOpenCurrentFile(uf) != 0) return error.RefOpenFailed;
    defer _ = unzCloseCurrentFile(uf);
    const size: usize = @as(u32, @truncate(e.info.uncompressed_size));
    const data = try gpa.alloc(u8, size);
    var done: usize = 0;
    var k: usize = 0;
    while (done < size) : (k += 1) {
        const want = @min(steps[k % steps.len], size - done);
        const n = unzReadCurrentFile(uf, data[done..].ptr, cast(c_uint, want));
        if (n <= 0) break;
        done += cast(usize, n);
        try testing.expectEqual(cast(c_long, done), unztell(uf));
    }
    return .{ .ok = done == size, .data = data };
}

fn readOurs(f: *pk3.File, size: usize, steps: []const usize) !Outcome {
    const data = try gpa.alloc(u8, size);
    var done: usize = 0;
    var k: usize = 0;
    var ok = true;
    while (done < size) : (k += 1) {
        const want = @min(steps[k % steps.len], size - done);
        const n = f.read(data[done..][0..want]) catch {
            ok = false;
            break;
        };
        if (n == 0) break;
        done += n;
        try testing.expectEqual(done, f.out);
    }
    if (ok and done == size) {
        // and then the end
        var one: [1]u8 = undefined;
        try testing.expectEqual(0, try f.read(&one));
    }
    return .{ .ok = ok and done == size, .data = data };
}

const Stats = struct {
    archives: usize = 0,
    opened: usize = 0,
    entries: usize = 0,
    /// read back as they should: the same both ways, or as in the
    /// original archive
    read_same: usize = 0,
    /// damaged entries that decompressed to their full size anyway
    damaged_ok: usize = 0,
    /// and that pk3.zig reported as damaged
    damaged_refused: usize = 0,
    /// refused in pieces, for damage after the size they should have
    more: usize = 0,
    /// entries pk3.zig refuses and unzip.c opened
    stricter: usize = 0,
    /// archives where unzip.c read a header past the end of the file
    past_eof: usize = 0,
};

fn report(what: []const u8, s: Stats) void {
    std.debug.print("pk3 {s}: {d} archives ({d} opened), {d} entries: {d} read as they should, " ++
        "{d} damaged but whole, {d} reported damaged, {d} only in pieces, {d} refused only by pk3.zig; " ++
        "{d} times unzip.c read a header past the end\n", .{
        what, s.archives, s.opened, s.entries, s.read_same, s.damaged_ok, s.damaged_refused, s.more, s.stricter, s.past_eof,
    });
}

/// Whether the last end record signature (where both readers look) has
/// fewer than the 20 bytes after it that pk3.zig reads.
fn endRecordCut(path: [*:0]const u8) bool {
    const f = std.c.fopen(path, "rb") orelse return false;
    defer _ = std.c.fclose(f);
    var buf: [0x10000]u8 = undefined;
    const n = std.c.fread(&buf, 1, buf.len, f);
    // only small damaged archives get here; the tail is what matters
    if (n == buf.len) return false;
    const at = std.mem.lastIndexOf(u8, buf[0..n], "PK\x05\x06") orelse return false;
    return n < at + 20;
}

const Mode = union(enum) {
    /// made here: must read back exactly these contents
    intact: []const Spec,
    /// a real archive: must read whole, the same both ways
    whole,
    /// a damaged copy of this (intact) archive
    damaged: *pk3.Archive,
};

/// Compares the two readers on the archive at `path`: the entry list and
/// whether each entry opens.  Intact archives are also read both ways.
/// Damaged ones are read with pk3.zig only: unzip.c's inflate (zlib 1.1.3)
/// frees memory twice on some invalid data (CVE-2002-0059, never fixed in
/// Q3's copy), and loops forever on a stored entry with fewer compressed
/// than uncompressed bytes.  An entry whose header and compressed bytes
/// the damage missed must still read back as it did.
fn compare(path: [*:0]const u8, mode: Mode, stats: *Stats) !void {
    const intact = mode != .damaged;
    stats.archives += 1;
    var ref: std.ArrayList(RefEntry) = .empty;
    defer ref.deinit(gpa);
    const uf_opt = try refList(path, &ref);
    defer if (uf_opt) |uf| {
        _ = unzClose(uf);
    };
    const arc_opt = pk3.open(path);
    defer if (arc_opt) |a| pk3.close(a);
    // unzip.c's getShort and getLong ignore short reads, leaving stack
    // garbage, so past the end of the file the two readers can differ:
    // pk3.zig refuses what does not fit, unzip.c reads on
    if (uf_opt != null and arc_opt == null and endRecordCut(path)) {
        stats.past_eof += 1;
        return;
    }
    try testing.expectEqual(uf_opt != null, arc_opt != null);
    const uf = uf_opt orelse {
        try testing.expect(!intact);
        return;
    };
    const arc = arc_opt.?;
    stats.opened += 1;

    if (arc.entries.len < ref.items.len and
        arc.size < ref.items[arc.entries.len].pos + arc.base + 46)
    {
        stats.past_eof += 1;
        ref.shrinkRetainingCapacity(arc.entries.len);
    }
    try testing.expectEqual(ref.items.len, arc.entries.len);
    if (mode == .intact) try testing.expectEqual(mode.intact.len, arc.entries.len);
    const steps = [_]usize{ 1, 7, 4096, 333, 65536, 2, 100000 };
    for (ref.items, arc.entries, 0..) |r, e, i| {
        stats.entries += 1;
        // the name, cut where files.c's 256-byte buffer cut it
        try testing.expectEqualStrings(r.name[0..@min(r.name_len, 255)], e.name);
        // unzip.c sign-extends to 64-bit longs; files.c keeps the low 32 bits
        try testing.expectEqual(@as(u32, @truncate(r.info.crc)), e.crc);
        try testing.expectEqual(@as(u32, @truncate(r.info.uncompressed_size)), e.uncompressed);
        if (mode == .intact) {
            const s = mode.intact[i];
            const want_name = s.name[0 .. std.mem.indexOfScalar(u8, s.name, 0) orelse s.name.len];
            try testing.expectEqualStrings(want_name[0..@min(want_name.len, 255)], e.name);
            try testing.expectEqual(std.hash.Crc32.hash(s.data), e.crc);
        }

        const f = pk3.openFile(arc, i) catch |err| {
            _ = unzSetCurrentFileInfoPosition(uf, r.pos);
            if (unzOpenCurrentFile(uf) == 0) {
                _ = unzCloseCurrentFile(uf);
                // only where pk3.zig is stricter by design
                const stored_mismatch = e.method == 0 and e.compressed != e.uncompressed;
                try testing.expect(err != error.OutOfMemory);
                try testing.expect(e.flags & 1 != 0 or stored_mismatch or dataPastEnd(arc, e));
                stats.stricter += 1;
            }
            try testing.expect(!intact);
            continue;
        };
        defer pk3.closeFile(f);
        // and the other way round
        _ = unzSetCurrentFileInfoPosition(uf, r.pos);
        if (unzOpenCurrentFile(uf) != 0) return error.TestUnexpectedResult;
        _ = unzCloseCurrentFile(uf);
        // damage can claim gigabytes
        if (64 << 20 < e.uncompressed) {
            try testing.expect(!intact);
            continue;
        }
        // every other one unpacked as it is read
        f.tried = i & 1 != 0;
        const ours = try readOurs(f, e.uncompressed, steps[(i + 3) % steps.len ..]);
        defer gpa.free(ours.data);

        switch (mode) {
            .intact, .whole => {
                const theirs = try readRef(uf, r, steps[i % steps.len ..]);
                defer gpa.free(theirs.data);
                try testing.expect(ours.ok and theirs.ok);
                try testing.expectEqualSlices(u8, theirs.data, ours.data);
                if (mode == .intact) try testing.expectEqualSlices(u8, mode.intact[i].data, ours.data);
                stats.read_same += 1;
            },
            .damaged => |orig| if (try untouched(orig, arc, f, i)) |want| {
                defer gpa.free(want);
                try testing.expect(ours.ok);
                try testing.expectEqualSlices(u8, want, ours.data);
                stats.read_same += 1;
            } else if (ours.ok) {
                stats.damaged_ok += 1;
            } else {
                stats.damaged_refused += 1;
            },
        }

        // rewind and read again, in pieces both ways and whole: the same
        for ([_]usize{ 777, 777, @max(1, e.uncompressed) }, 0..) |step, way| {
            const g = try pk3.openFile(arc, i);
            defer pk3.closeFile(g);
            g.tried = way == 0;
            f.reset();
            const again = try readOurs(if (way == 2) f else g, e.uncompressed, &.{step});
            defer gpa.free(again.data);
            if (ours.ok != again.ok) {
                // in pieces it is unpacked further than what is read, how far
                // depends on their size, and damage there is found: only if
                // there is more than should be
                try testing.expect(g.ready.len == 0 and try holdsMore(arc, f));
                stats.more += 1;
            } else if (ours.ok) try testing.expectEqualSlices(u8, ours.data, again.data);
        }
    }
}

/// If entry i of the damaged archive is entry i of the original, with its
/// compressed bytes where they were and unchanged, what it holds.
fn untouched(orig: *pk3.Archive, arc: *pk3.Archive, f: *pk3.File, i: usize) !?[]u8 {
    if (orig.entries.len <= i) return null;
    const o = orig.entries[i];
    const e = arc.entries[i];
    if (!std.mem.eql(u8, o.name, e.name) or o.crc != e.crc or o.compressed != e.compressed or
        o.uncompressed != e.uncompressed or o.method != e.method or o.flags != e.flags) return null;
    const of = try pk3.openFile(orig, i);
    defer pk3.closeFile(of);
    if (of.data != f.data) return null;
    const a = try gpa.alloc(u8, e.compressed);
    defer gpa.free(a);
    const b = try gpa.alloc(u8, e.compressed);
    defer gpa.free(b);
    if (!orig.readAt(of.data, a) or !arc.readAt(f.data, b) or !std.mem.eql(u8, a, b)) return null;
    const want = try readOurs(of, e.uncompressed, &.{65536});
    try testing.expect(want.ok);
    return want.data;
}

/// Whether the data goes on after the size it should have
fn holdsMore(arc: *pk3.Archive, f: *pk3.File) !bool {
    const from = try gpa.alloc(u8, f.entry.compressed);
    defer gpa.free(from);
    try testing.expect(arc.readAt(f.data, from));
    const to = try gpa.alloc(u8, f.entry.uncompressed);
    defer gpa.free(to);
    return @import("inflate").inflate(to, from).end == .full;
}

fn dataPastEnd(a: *pk3.Archive, e: pk3.Entry) bool {
    var h: [30]u8 = undefined;
    if (!a.readAt(a.base + e.local, &h)) return true;
    const data = a.base + e.local + 30 + std.mem.readInt(u16, h[26..28], .little) + std.mem.readInt(u16, h[28..30], .little);
    return a.size < data or a.size - data < e.compressed;
}

// ---- making archives ----------------------------------------------------------

const Spec = struct {
    name: []const u8,
    data: []const u8,
    method: u16 = 8,
    /// sizes and CRC in a data descriptor after the data (flag bit 3)
    descriptor: bool = false,
    extra: []const u8 = "",
    comment: []const u8 = "",
};

fn deflate(data: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, 64);
    defer aw.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var c = try flate.Compress.init(&aw.writer, window, .raw, .default);
    try c.writer.writeAll(data);
    try c.finish();
    return aw.toOwnedSlice();
}

fn put16(l: *std.ArrayList(u8), v: anytype) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, cast(u16, v), .little);
    try l.appendSlice(gpa, &b);
}
fn put32(l: *std.ArrayList(u8), v: anytype) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, cast(u32, v), .little);
    try l.appendSlice(gpa, &b);
}

/// A zip archive of `specs`, after `prefix` bytes (offsets in it count from
/// the end of the prefix, as a self-extractor's do), with an archive comment.
fn makeZip(specs: []const Spec, prefix: []const u8, comment: []const u8) ![]u8 {
    var z: std.ArrayList(u8) = .empty;
    errdefer z.deinit(gpa);
    try z.appendSlice(gpa, prefix);
    const offsets = try gpa.alloc(usize, specs.len);
    defer gpa.free(offsets);
    const csizes = try gpa.alloc(usize, specs.len);
    defer gpa.free(csizes);
    for (specs, 0..) |s, i| {
        const body = if (s.method == 8) try deflate(s.data) else try gpa.dupe(u8, s.data);
        defer gpa.free(body);
        const crc = std.hash.Crc32.hash(s.data);
        offsets[i] = z.items.len - prefix.len;
        csizes[i] = body.len;
        try put32(&z, 0x04034b50);
        try put16(&z, 20);
        try put16(&z, @as(u16, if (s.descriptor) 8 else 0));
        try put16(&z, s.method);
        try put32(&z, 0);
        try put32(&z, if (s.descriptor) @as(u32, 0) else crc);
        try put32(&z, if (s.descriptor) @as(usize, 0) else body.len);
        try put32(&z, if (s.descriptor) @as(usize, 0) else s.data.len);
        try put16(&z, s.name.len);
        try put16(&z, s.extra.len);
        try z.appendSlice(gpa, s.name);
        try z.appendSlice(gpa, s.extra);
        try z.appendSlice(gpa, body);
        if (s.descriptor) {
            try put32(&z, 0x08074b50);
            try put32(&z, crc);
            try put32(&z, body.len);
            try put32(&z, s.data.len);
        }
    }
    const cd_start = z.items.len;
    for (specs, 0..) |s, i| {
        try put32(&z, 0x02014b50);
        try put16(&z, 20);
        try put16(&z, 20);
        try put16(&z, @as(u16, if (s.descriptor) 8 else 0));
        try put16(&z, s.method);
        try put32(&z, 0);
        try put32(&z, std.hash.Crc32.hash(s.data));
        try put32(&z, csizes[i]);
        try put32(&z, s.data.len);
        try put16(&z, s.name.len);
        try put16(&z, s.extra.len);
        try put16(&z, s.comment.len);
        try put16(&z, 0);
        try put16(&z, 0);
        try put32(&z, 0);
        try put32(&z, offsets[i]);
        try z.appendSlice(gpa, s.name);
        try z.appendSlice(gpa, s.extra);
        try z.appendSlice(gpa, s.comment);
    }
    const cd_len = z.items.len - cd_start;
    try put32(&z, 0x06054b50);
    try put16(&z, 0);
    try put16(&z, 0);
    try put16(&z, specs.len);
    try put16(&z, specs.len);
    try put32(&z, cd_len);
    try put32(&z, cd_start - prefix.len);
    try put16(&z, comment.len);
    try z.appendSlice(gpa, comment);
    return z.toOwnedSlice(gpa);
}

// ---- files ------------------------------------------------------------------------

const Tmp = struct {
    dir: testing.TmpDir,
    path_buf: [256]u8 = undefined,

    fn write(t: *Tmp, name: []const u8, data: []const u8) ![*:0]const u8 {
        try t.dir.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
        return (try std.fmt.bufPrintSentinel(&t.path_buf, ".zig-cache/tmp/{s}/{s}", .{ t.dir.sub_path, name }, 0)).ptr;
    }
};

fn fill(rng: std.Random, buf: []u8, kind: usize) void {
    switch (kind % 4) {
        0 => rng.bytes(buf),
        1 => for (buf, 0..) |*b, i| {
            b.* = "textures/ut4_casa/wall_0"[i % 24];
        },
        2 => @memset(buf, 0),
        else => for (buf, 0..) |*b, i| {
            b.* = if (rng.uintLessThan(u8, 8) == 0) rng.int(u8) else @truncate(i / 7);
        },
    }
}

const Archives = struct {
    datas: std.ArrayList([]u8) = .empty,
    sets: [6][]Spec = undefined,
    names: std.ArrayList([]u8) = .empty,

    fn deinit(a: *Archives) void {
        for (a.datas.items) |d| gpa.free(d);
        a.datas.deinit(gpa);
        for (a.names.items) |d| gpa.free(d);
        a.names.deinit(gpa);
        for (a.sets) |s| gpa.free(s);
    }

    fn data(a: *Archives, rng: std.Random, len: usize, kind: usize) ![]const u8 {
        const d = try gpa.alloc(u8, len);
        fill(rng, d, kind);
        try a.datas.append(gpa, d);
        return d;
    }
};

fn makeSets(rng: std.Random, a: *Archives) !void {
    const long_name = try gpa.alloc(u8, 300);
    for (long_name, 0..) |*c, i| c.* = 'a' + cast(u8, i % 26);
    try a.names.append(gpa, long_name);
    const exact = try gpa.alloc(u8, 256);
    @memset(exact, 'q');
    try a.names.append(gpa, exact);

    // 0: the kinds of entry a pk3 has
    var s0: std.ArrayList(Spec) = .empty;
    try s0.append(gpa, .{ .name = "scripts/", .data = "", .method = 0 });
    try s0.append(gpa, .{ .name = "scripts/casa.shader", .data = try a.data(rng, 5000, 1) });
    try s0.append(gpa, .{ .name = "maps/ut4_casa.bsp", .data = try a.data(rng, 300000, 3) });
    try s0.append(gpa, .{ .name = "sound/x.wav", .data = try a.data(rng, 70000, 0), .method = 0 });
    try s0.append(gpa, .{ .name = "empty.txt", .data = "" });
    try s0.append(gpa, .{ .name = "Models/Players/A.MD3", .data = try a.data(rng, 1, 2) });
    try s0.append(gpa, .{ .name = "zeros.dat", .data = try a.data(rng, 200000, 2) });
    a.sets[0] = try s0.toOwnedSlice(gpa);

    // 1: data descriptors, extra fields, entry comments
    var s1: std.ArrayList(Spec) = .empty;
    try s1.append(gpa, .{ .name = "a.cfg", .data = try a.data(rng, 1234, 1), .descriptor = true });
    try s1.append(gpa, .{ .name = "b.bin", .data = try a.data(rng, 40000, 0), .extra = "UT\x05\x00\x01abcd" });
    try s1.append(gpa, .{ .name = "c.bin", .data = try a.data(rng, 3, 3), .comment = "hello" });
    try s1.append(gpa, .{ .name = "d.raw", .data = try a.data(rng, 999, 3), .method = 0, .descriptor = true });
    a.sets[1] = try s1.toOwnedSlice(gpa);

    // 2: odd names (cut at 255 and at a NUL; empty)
    var s2: std.ArrayList(Spec) = .empty;
    try s2.append(gpa, .{ .name = long_name, .data = try a.data(rng, 10, 1) });
    try s2.append(gpa, .{ .name = exact, .data = try a.data(rng, 10, 1) });
    try s2.append(gpa, .{ .name = "nul\x00hidden.txt", .data = try a.data(rng, 10, 1) });
    try s2.append(gpa, .{ .name = "", .data = try a.data(rng, 10, 1) });
    a.sets[2] = try s2.toOwnedSlice(gpa);

    // 3: one entry; 4: many small ones; 5: none (unzip.c refuses that)
    var s3: std.ArrayList(Spec) = .empty;
    try s3.append(gpa, .{ .name = "only.qvm", .data = try a.data(rng, 65537, 3) });
    a.sets[3] = try s3.toOwnedSlice(gpa);
    var s4: std.ArrayList(Spec) = .empty;
    for (0..600) |i| {
        const n = try std.fmt.allocPrint(gpa, "dir{d}/file{d}.txt", .{ i % 7, i });
        try a.names.append(gpa, n);
        try s4.append(gpa, .{ .name = n, .data = try a.data(rng, rng.uintLessThan(usize, 300), i), .method = if (i % 5 == 0) 0 else 8 });
    }
    a.sets[4] = try s4.toOwnedSlice(gpa);
    a.sets[5] = try gpa.alloc(Spec, 0);
}

/// Damages a copy of `zip`: flipped bytes (more of them near the headers,
/// where they matter most), a truncation, or both.
fn damage(rng: std.Random, zip: []const u8) ![]u8 {
    var len = zip.len;
    if (rng.uintLessThan(u8, 4) == 0 and 0 < len) len = rng.uintLessThan(usize, len);
    const d = try gpa.dupe(u8, zip[0..len]);
    if (d.len == 0) return d;
    const flips = 1 + rng.uintLessThan(usize, 4);
    for (0..flips) |_| {
        const at = switch (rng.uintLessThan(u8, 3)) {
            // the end: directory and end record
            0 => d.len - 1 - rng.uintLessThan(usize, @min(d.len, 2048)),
            // the start: first local header and data
            1 => rng.uintLessThan(usize, @min(d.len, 512)),
            else => rng.uintLessThan(usize, d.len),
        };
        d[at] = switch (rng.uintLessThan(u8, 4)) {
            0 => 0,
            1 => 0xff,
            2 => d[at] ^ (@as(u8, 1) << rng.int(u3)),
            else => rng.int(u8),
        };
    }
    return d;
}

test "pk3 reader matches unzip.c on made and damaged archives" {
    var prng = std.Random.DefaultPrng.init(0x9b3);
    const rng = prng.random();
    var tmp: Tmp = .{ .dir = testing.tmpDir(.{}) };
    defer tmp.dir.cleanup();
    var a: Archives = .{};
    defer a.deinit();
    try makeSets(rng, &a);

    var stats: Stats = .{};
    const prefixes = [_][]const u8{ "", "MZ self-extractor stub \x00\x01\x02" };
    const comments = [_][]const u8{ "", "an archive comment", "a comment holding an end record signature PK\x05\x06 ..........................." };
    for (a.sets, 0..) |set, si| {
        for (prefixes) |prefix| for (comments) |comment| {
            const zip = try makeZip(set, prefix, comment);
            defer gpa.free(zip);
            const path = try tmp.write("intact.zip", zip);
            // the end record at offset 0 (an empty archive), or the
            // last signature in the comment: neither opens it
            if ((set.len == 0 and prefix.len == 0) or std.mem.indexOf(u8, comment, "PK") != null) {
                try testing.expect(pk3.open(path) == null);
                try testing.expect(unzOpen(path) == null);
                continue;
            }
            try compare(path, .{ .intact = set }, &stats);

            // damaged copies (fewer of the big archives)
            const orig = pk3.open(path).?;
            defer pk3.close(orig);
            const rounds: usize = if (si == 0 or si == 4) 60 else 250;
            for (0..rounds) |_| {
                const bad = try damage(rng, zip);
                defer gpa.free(bad);
                try compare(try tmp.write("damaged.zip", bad), .{ .damaged = orig }, &stats);
            }
        };
    }
    report("made and damaged", stats);
}

test "files of one archive read independently" {
    var prng = std.Random.DefaultPrng.init(7);
    const rng = prng.random();
    var tmp: Tmp = .{ .dir = testing.tmpDir(.{}) };
    defer tmp.dir.cleanup();
    var a: Archives = .{};
    defer a.deinit();
    try makeSets(rng, &a);
    const zip = try makeZip(a.sets[0], "", "");
    defer gpa.free(zip);
    const arc = pk3.open(try tmp.write("two.zip", zip)).?;
    defer pk3.close(arc);
    // the 300 kB deflated entry and the 70 kB stored one, interleaved, plus
    // a second reader of the first
    const f1 = try pk3.openFile(arc, 2);
    defer pk3.closeFile(f1);
    const f2 = try pk3.openFile(arc, 3);
    defer pk3.closeFile(f2);
    const f3 = try pk3.openFile(arc, 2);
    defer pk3.closeFile(f3);
    const files = [_]*pk3.File{ f1, f2, f3 };
    const want = [_][]const u8{ a.sets[0][2].data, a.sets[0][3].data, a.sets[0][2].data };
    var done = [_]usize{ 0, 0, 0 };
    var buf: [5000]u8 = undefined;
    var k: usize = 0;
    while (done[0] < want[0].len or done[1] < want[1].len or done[2] < want[2].len) : (k += 1) {
        const i = rng.uintLessThan(usize, 3);
        const n = try files[i].read(buf[0..@min(buf.len, 1 + rng.uintLessThan(usize, buf.len))]);
        try testing.expectEqualSlices(u8, want[i][done[i]..][0..n], buf[0..n]);
        done[i] += n;
    }
    // the C entry points
    try testing.expectEqual(@as(c_int, 0), pk3.PK3_Read(f1, &buf, buf.len));
    try testing.expectEqual(cast(c_long, want[0].len), pk3.PK3_Tell(f1));
    pk3.PK3_Rewind(f1);
    try testing.expectEqual(@as(c_int, buf.len), pk3.PK3_Read(f1, &buf, buf.len));
    try testing.expectEqualSlices(u8, want[0][0..buf.len], &buf);
    try testing.expectEqual(@as(c_int, 0), pk3.PK3_Read(f1, &buf, 0));
}

test "a big file is unpacked at once only for a read of most of it" {
    var prng = std.Random.DefaultPrng.init(11);
    const rng = prng.random();
    var tmp: Tmp = .{ .dir = testing.tmpDir(.{}) };
    defer tmp.dir.cleanup();
    const big = try gpa.alloc(u8, (1 << 20) + 5000);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = if (i % 3 == 0) rng.int(u8) else @truncate(i >> 9);
    const specs = [_]Spec{ .{ .name = "big", .data = big }, .{ .name = "small", .data = big[0 .. 1 << 20] } };
    const zip = try makeZip(&specs, "", "");
    defer gpa.free(zip);
    const arc = pk3.open(try tmp.write("big.zip", zip)).?;
    defer pk3.close(arc);
    const buf = try gpa.alloc(u8, big.len);
    defer gpa.free(buf);

    // a stream: never kept
    const music = try pk3.openFile(arc, 0);
    defer pk3.closeFile(music);
    var at: usize = 0;
    while (at < big.len) {
        const n = try music.read(buf[at..@min(big.len, at + 40000)]);
        try testing.expect(n != 0 and music.ready.len == 0);
        at += n;
    }
    try testing.expectEqualSlices(u8, big, buf);

    // a header, then the rest; and again from the start
    const sound = try pk3.openFile(arc, 0);
    defer pk3.closeFile(sound);
    for ([_]usize{ 0, big.len }) |kept| {
        try testing.expectEqual(kept, sound.ready.len);
        @memset(buf, 0);
        try testing.expectEqual(44, try sound.read(buf[0..44]));
        try testing.expectEqual(big.len - 144, try sound.read(buf[44 .. big.len - 100]));
        try testing.expectEqual(100, try sound.read(buf[big.len - 100 ..]));
        try testing.expectEqual(0, try sound.read(buf[0..1]));
        try testing.expectEqualSlices(u8, big, buf);
        sound.reset();
    }

    // a small one: at the first read
    const small = try pk3.openFile(arc, 1);
    defer pk3.closeFile(small);
    try testing.expectEqual(1, try small.read(buf[0..1]));
    try testing.expectEqual(1 << 20, small.ready.len);
}

test "damaged deflate data reads as an error, zeroed" {
    var tmp: Tmp = .{ .dir = testing.tmpDir(.{}) };
    defer tmp.dir.cleanup();
    var data: [20000]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i * 7 / 3);
    const specs = [_]Spec{.{ .name = "x", .data = &data }};
    const zip = try makeZip(&specs, "", "");
    defer gpa.free(zip);
    // an invalid block type (3) at the start of the deflate stream
    zip[30 + 1] |= 0x06;
    const arc = pk3.open(try tmp.write("bad.zip", zip)).?;
    defer pk3.close(arc);
    const f = try pk3.openFile(arc, 0);
    defer pk3.closeFile(f);
    var buf: [100]u8 = undefined;
    @memset(&buf, 0xaa);
    try testing.expectEqual(@as(c_int, -1), pk3.PK3_Read(f, &buf, buf.len));
    try testing.expect(std.mem.allEqual(u8, &buf, 0));
    try testing.expectEqual(@as(c_int, -1), pk3.PK3_Read(f, &buf, buf.len));
}

test "corpus (PK3_CORPUS=dir)" {
    const dir_path = std.c.getenv("PK3_CORPUS") orelse return error.SkipZigTest;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);
    var tmp: Tmp = .{ .dir = testing.tmpDir(.{}) };
    defer tmp.dir.cleanup();
    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();
    var stats: Stats = .{};
    var damaged: Stats = .{};
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (!std.mem.endsWith(u8, ent.name, ".pk3")) continue;
        var path_buf: [4096]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ std.mem.span(dir_path), ent.name }, 0);
        try compare(path, .whole, &stats);
        const zip = try dir.readFileAlloc(io, ent.name, gpa, .limited(1 << 30));
        defer gpa.free(zip);
        if (4 << 20 < zip.len) continue;
        const orig = pk3.open(path).?;
        defer pk3.close(orig);
        for (0..40) |_| {
            const bad = try damage(rng, zip);
            defer gpa.free(bad);
            try compare(try tmp.write("damaged.pk3", bad), .{ .damaged = orig }, &damaged);
        }
    }
    report("corpus", stats);
    report("corpus damaged", damaged);
}

test "speed (PK3_BENCH=dir)" {
    const dir_path = std.c.getenv("PK3_BENCH") orelse return error.SkipZigTest;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, std.mem.span(dir_path), .{ .iterate = true });
    defer dir.close(io);
    const buf = try gpa.alloc(u8, 64 << 20);
    defer gpa.free(buf);
    var t_ref: i96 = 0;
    var t_ours: i96 = 0;
    var bytes: u64 = 0;
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        if (!std.mem.endsWith(u8, ent.name, ".pk3")) continue;
        var path_buf: [4096]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ std.mem.span(dir_path), ent.name }, 0);
        // as files.c does it: open the archive, then each file, read it whole
        const t0 = std.Io.Timestamp.now(io, .awake);
        var ref: std.ArrayList(RefEntry) = .empty;
        defer ref.deinit(gpa);
        const uf = (try refList(path, &ref)).?;
        for (ref.items) |r| {
            _ = unzSetCurrentFileInfoPosition(uf, r.pos);
            _ = unzOpenCurrentFile(uf);
            const n: u32 = @truncate(r.info.uncompressed_size);
            try testing.expectEqual(cast(c_int, n), if (n == 0) 0 else unzReadCurrentFile(uf, buf.ptr, n));
            _ = unzCloseCurrentFile(uf);
            bytes += n;
        }
        _ = unzClose(uf);
        const t1 = std.Io.Timestamp.now(io, .awake);
        t_ref += t0.durationTo(t1).toNanoseconds();
        const arc = pk3.open(path).?;
        for (0..arc.entries.len) |i| {
            const f = try pk3.openFile(arc, i);
            const n = arc.entries[i].uncompressed;
            try testing.expectEqual(cast(c_int, n), pk3.PK3_Read(f, buf.ptr, cast(c_int, n)));
            pk3.closeFile(f);
        }
        pk3.close(arc);
        t_ours += t1.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
    }
    std.debug.print("pk3 speed: {d} MB uncompressed; unzip.c {d} ms, pk3.zig {d} ms\n", .{
        bytes >> 20, @divTrunc(t_ref, std.time.ns_per_ms), @divTrunc(t_ours, std.time.ns_per_ms),
    });
}
