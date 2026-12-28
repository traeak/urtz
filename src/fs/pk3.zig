//! pk3 (zip) archive reading for src/qcommon/files.zig, replacing code/qcommon/unzip.c
//! (Gilles Vollant's unzip 0.15 with its bundled zlib 1.1.3 inflate).
//!
//! An archive is opened once: its central directory is parsed into memory
//! and the file stays open.  Each file opened inside it gets a reader of
//! its own (position, inflate state, buffers), so any number can be open at
//! once; unzip.c kept one "current file" per archive, which every open file
//! of that archive shared (opening a second one broke the first).  Readers
//! seek before every read of the archive, so they can share its FILE.
//! A file read whole, as most are, is unpacked by src/inflate.zig, one read
//! in pieces by std.compress.flate.
//!
//! What is accepted is what unzip.c accepted, so that the same pk3s load
//! and the pure checksums (CRCs of the central directory entries, in order)
//! come out the same:
//!   - the end-of-central-directory record is the last "PK\x05\x06" in the
//!     final 64 KiB, not at offset 0, on disk 0, with the two entry counts
//!     equal and the directory ending at or before it; bytes before the
//!     archive (a self-extractor stub) shift every offset;
//!   - central directory entries are read in order and the list stops at
//!     the first that is bad (wrong signature, or past the end of the file),
//!     keeping the ones before it;
//!   - names longer than 255 bytes are cut to 255 (unzip.c left them
//!     unterminated) and end at a NUL byte, as C strings do;
//!   - a file opens if its local header agrees with the central one
//!     (method; CRC and sizes unless bit 3 says they follow the data; name
//!     length) and the method is stored or deflate.
//! Stricter than unzip.c: encrypted entries (flag bit 0, which unzip.c read
//! as garbage) and entries whose data runs past the end of the archive do
//! not open; damaged deflate data is reported (-1) and the rest of the
//! caller's buffer zeroed.  Like unzip.c, CRCs of the data are not checked
//! and Zip64 is not supported.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const Io = std.Io;
const flate = std.compress.flate;
const inflate = @import("inflate").inflate;
const alloc = std.heap.c_allocator;

const FILE = opaque {};
extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern fn fclose(f: *FILE) c_int;
extern fn fread(ptr: [*]u8, size: usize, n: usize, f: *FILE) usize;
// 64-bit offsets: `long` is 32 bits on Windows.
const fseek64 = if (builtin.os.tag == .windows)
    struct {
        extern fn _fseeki64(f: *FILE, off: i64, whence: c_int) c_int;
    }._fseeki64
else
    struct {
        extern fn fseek(f: *FILE, off: c_long, whence: c_int) c_int;
    }.fseek;
const ftell64 = if (builtin.os.tag == .windows)
    struct {
        extern fn _ftelli64(f: *FILE) i64;
    }._ftelli64
else
    struct {
        extern fn ftell(f: *FILE) c_long;
    }.ftell;
const SEEK_SET = 0;
const SEEK_END = 2;

const max_name = 255;
const eocd_sig = 0x06054b50;
const central_sig = 0x02014b50;
const local_sig = 0x04034b50;
/// the end record's fields up to the central directory offset; unzip.c
/// read the comment length after them too, but did not use it
const eocd_len = 20;
const central_len = 46;
const local_len = 30;

pub const Entry = struct {
    name: [:0]const u8,
    crc: u32,
    compressed: u32,
    uncompressed: u32,
    method: u16,
    flags: u16,
    /// local header offset, before adding the archive's base
    local: u32,
    /// the name length stored, before cutting at 255 or a NUL
    name_len: u16,
};

pub const Archive = struct {
    file: *FILE,
    size: u64,
    /// bytes before the archive (a self-extractor stub, say)
    base: u64,
    entries: []Entry,
    names: []u8,

    pub fn readAt(a: *Archive, off: u64, buf: []u8) bool {
        if (buf.len == 0) return true;
        if (a.size < off or a.size - off < buf.len) return false;
        if (fseek64(a.file, @intCast(off), SEEK_SET) != 0) return false;
        return fread(buf.ptr, 1, buf.len, a.file) == buf.len;
    }
};

fn le16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}
fn le32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .little);
}

/// Finds the end-of-central-directory record as unzlocal_SearchCentralDir
/// did: the last signature that starts in the final 0xffff bytes and has
/// all 4 bytes in the file.  0 means not found (unzip.c's quirk: a record
/// at offset 0, an empty archive, is not found either).
fn findEnd(a: *Archive) ?u64 {
    const back: u64 = @min(0xffff, a.size);
    if (back <= 4) return null;
    const start = a.size - back;
    const buf = alloc.alloc(u8, cast(usize, back)) catch return null;
    defer alloc.free(buf);
    if (!a.readAt(start, buf)) return null;
    var i: usize = buf.len - 4;
    while (true) : (i -= 1) {
        if (le32(buf[i..]) == eocd_sig) {
            const pos = start + i;
            return if (pos == 0) null else pos;
        }
        if (i == 0) return null;
    }
}

pub fn open(path: [*:0]const u8) ?*Archive {
    const f = fopen(path, "rb") orelse return null;
    const a = alloc.create(Archive) catch {
        _ = fclose(f);
        return null;
    };
    a.* = .{ .file = f, .size = 0, .base = 0, .entries = &.{}, .names = &.{} };
    if (!load(a)) {
        close(a);
        return null;
    }
    return a;
}

fn load(a: *Archive) bool {
    if (fseek64(a.file, 0, SEEK_END) != 0) return false;
    const size = ftell64(a.file);
    if (size < 0) return false;
    a.size = cast(u64, size);

    const end = findEnd(a) orelse return false;
    var rec: [eocd_len]u8 = undefined;
    if (!a.readAt(end, &rec)) return false;
    const disk = le16(rec[4..]);
    const cd_disk = le16(rec[6..]);
    const count = le16(rec[8..]);
    const count_cd = le16(rec[10..]);
    const cd_size: u64 = le32(rec[12..]);
    const cd_off: u64 = le32(rec[16..]);
    if (disk != 0 or cd_disk != 0 or count != count_cd) return false;
    if (end < cd_off + cd_size) return false;
    a.base = end - (cd_off + cd_size);

    // unzip.c read entries one by one from here, as far as the file goes;
    // read all of that and parse it.
    const cd_start = cd_off + a.base;
    const avail = a.size - cd_start; // cd_start <= end < size
    const cd = alloc.alloc(u8, cast(usize, avail)) catch return false;
    defer alloc.free(cd);
    if (!a.readAt(cd_start, cd)) return false;

    var entries = alloc.alloc(Entry, count) catch return false;
    var names_len: usize = 0;
    var n: usize = 0;
    var pos: usize = 0;
    // first pass: how many entries are good, and the room for their names
    while (n < count) : (n += 1) {
        if (cd.len - pos < central_len or le32(cd[pos..]) != central_sig) break;
        const h = cd[pos..];
        const name_len = le16(h[28..]);
        // unzip.c read up to 256 bytes of the name into a 256-byte buffer
        if (cd.len - pos - central_len < @min(name_len, max_name + 1)) break;
        const raw = cd[pos + central_len ..][0..@min(name_len, max_name)];
        const len = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        entries[n] = .{
            .name = undefined,
            .flags = le16(h[8..]),
            .method = le16(h[10..]),
            .crc = le32(h[16..]),
            .compressed = le32(h[20..]),
            .uncompressed = le32(h[24..]),
            .local = le32(h[42..]),
            .name_len = name_len,
        };
        names_len += len + 1;
        pos += central_len + @as(usize, name_len) + le16(h[30..]) + le16(h[32..]);
        if (cd.len < pos) {
            // the next header cannot be read: unzip.c would fail on it
            n += 1;
            break;
        }
    }
    a.names = alloc.alloc(u8, names_len) catch {
        alloc.free(entries);
        return false;
    };
    // second pass: copy the names
    var at: usize = 0;
    pos = 0;
    for (entries[0..n]) |*e| {
        const h = cd[pos..];
        const name_len = le16(h[28..]);
        const raw = cd[pos + central_len ..][0..@min(name_len, max_name)];
        const len = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        @memcpy(a.names[at..][0..len], raw[0..len]);
        a.names[at + len] = 0;
        e.name = a.names[at .. at + len :0];
        at += len + 1;
        pos += central_len + @as(usize, name_len) + le16(h[30..]) + le16(h[32..]);
    }
    if (n < count) entries = alloc.realloc(entries, n) catch entries[0..n];
    a.entries = entries[0..n];
    return true;
}

pub fn close(a: *Archive) void {
    _ = fclose(a.file);
    if (a.entries.len != 0) alloc.free(a.entries);
    if (a.names.len != 0) alloc.free(a.names);
    alloc.destroy(a);
}

pub const File = struct {
    arc: *Archive,
    entry: *const Entry,
    /// archive offset of the first data byte
    data: u64,
    /// compressed bytes taken from the archive so far
    in_pos: u64,
    /// uncompressed bytes returned so far
    out: u64,
    failed: bool,
    /// all that the data holds has been returned, if less than it should be
    ended: bool,
    /// the file unpacked, once that was worth it; empty before
    ready: []u8,
    /// that was tried
    tried: bool,
    src: Io.Reader,
    dec: flate.Decompress,
    in_buf: [16384]u8,
    window: [flate.max_window_len]u8,

    fn srcStream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const f: *File = @alignCast(@fieldParentPtr("src", r));
        const left = f.entry.compressed - f.in_pos;
        if (left == 0) return error.EndOfStream;
        const dest = limit.min(.limited64(left)).slice(try w.writableSliceGreedy(1));
        if (!f.arc.readAt(f.data + f.in_pos, dest)) return error.ReadFailed;
        f.in_pos += dest.len;
        w.advance(dest.len);
        return dest.len;
    }

    pub fn reset(f: *File) void {
        f.in_pos = 0;
        f.out = 0;
        f.failed = false;
        f.ended = false;
        f.src = .{
            .vtable = &.{ .stream = srcStream },
            .buffer = &f.in_buf,
            .seek = 0,
            .end = 0,
        };
        f.dec = .init(&f.src, .raw, &f.window);
    }

    /// Up to this size a file is unpacked at its first read, however little
    /// that asks for: about 2 ms, for a file that is read in small pieces.
    const small = 1 << 20;

    /// Unpacks the file into memory if that is likely to be the cheaper way:
    /// it is small, or a read wants most of it (a sound, after its header).
    /// Only a file with nothing wrong is kept: any other is unpacked as it is
    /// read, and fails where the damage is.
    fn prepare(f: *File, want: usize) void {
        if (f.tried or want == 0) return;
        const size: usize = f.entry.uncompressed;
        if (small < size and want < size - size / 4) return;
        f.tried = true;
        const from = alloc.alloc(u8, f.entry.compressed) catch return;
        defer alloc.free(from);
        if (!f.arc.readAt(f.data, from)) return;
        const to = alloc.alloc(u8, size) catch return;
        const r = inflate(to, from);
        if (r.end != .whole or r.len != size) return alloc.free(to);
        f.ready = to;
    }

    /// All of a file at once, which is read into memory as it is packed; null
    /// if there is no room for that.
    fn readWhole(f: *File, dest: []u8) ?error{Damaged}!usize {
        const from = alloc.alloc(u8, f.entry.compressed) catch return null;
        defer alloc.free(from);
        if (!f.arc.readAt(f.data, from)) return error.Damaged;
        const r = inflate(dest, from);
        if (r.end == .damaged) return error.Damaged;
        f.ended = true;
        return r.len;
    }

    /// Up to buf.len bytes; 0 at the end; error.Damaged when the data does
    /// not decompress or the archive cannot be read.
    pub fn read(f: *File, buf: []u8) error{Damaged}!usize {
        if (f.failed) return error.Damaged;
        if (f.ended) return 0;
        const want: usize = cast(usize, @min(buf.len, f.entry.uncompressed - f.out));
        const dest = buf[0..want];
        const got: usize = switch (f.entry.method) {
            0 => if (f.arc.readAt(f.data + f.out, dest)) want else {
                f.failed = true;
                return error.Damaged;
            },
            else => got: {
                const whole = f.ready.len == 0 and f.out == 0 and f.in_pos == 0 and want == f.entry.uncompressed and want != 0;
                if (whole) if (f.readWhole(dest)) |r| break :got r catch {
                    f.failed = true;
                    return error.Damaged;
                };
                f.prepare(want);
                if (f.ready.len != 0) {
                    @memcpy(dest, f.ready[cast(usize, f.out)..][0..want]);
                    break :got want;
                }
                break :got f.dec.reader.readSliceShort(dest) catch {
                    f.failed = true;
                    return error.Damaged;
                };
            },
        };
        f.out += got;
        return got;
    }
};

pub const OpenError = error{ Damaged, Unsupported, OutOfMemory };

pub fn openFile(a: *Archive, index: usize) OpenError!*File {
    const e = &a.entries[index];
    if (e.method != 0 and e.method != 8) return error.Unsupported;
    if (e.flags & 1 != 0) return error.Unsupported;
    var h: [local_len]u8 = undefined;
    const at = a.base + e.local;
    if (!a.readAt(at, &h) or le32(&h) != local_sig) return error.Damaged;
    const flags = le16(h[6..]);
    if (le16(h[8..]) != e.method) return error.Damaged;
    if (flags & 8 == 0 and (le32(h[14..]) != e.crc or le32(h[18..]) != e.compressed or
        le32(h[22..]) != e.uncompressed)) return error.Damaged;
    if (le16(h[26..]) != e.name_len) return error.Damaged;
    const data = at + local_len + le16(h[26..]) + le16(h[28..]);
    if (a.size < data or a.size - data < e.compressed) return error.Damaged;
    if (e.method == 0 and e.compressed != e.uncompressed) return error.Damaged;

    const f = try alloc.create(File);
    f.arc = a;
    f.entry = e;
    f.data = data;
    f.ready = &.{};
    f.tried = false;
    f.reset();
    return f;
}

pub fn closeFile(f: *File) void {
    if (f.ready.len != 0) alloc.free(f.ready);
    alloc.destroy(f);
}

// ---- C ABI (code/qcommon/pk3.h) ---------------------------------------------

pub export fn PK3_Open(path: [*:0]const u8) ?*Archive {
    return open(path);
}

pub export fn PK3_Close(a: *Archive) void {
    close(a);
}

pub export fn PK3_NumFiles(a: *const Archive) c_int {
    return cast(c_int, a.entries.len);
}

pub export fn PK3_FileName(a: *const Archive, i: c_int) [*:0]const u8 {
    return a.entries[cast(usize, i)].name.ptr;
}

pub export fn PK3_FileCRC(a: *const Archive, i: c_int) c_uint {
    return a.entries[cast(usize, i)].crc;
}

pub export fn PK3_FileSize(a: *const Archive, i: c_int) c_uint {
    return a.entries[cast(usize, i)].uncompressed;
}

pub export fn PK3_OpenFile(a: *Archive, i: c_int) ?*File {
    return openFile(a, cast(usize, i)) catch null;
}

pub export fn PK3_Read(f: *File, buf: ?*anyopaque, len: c_int) c_int {
    if (len <= 0) return 0;
    const dest = @as([*]u8, @ptrCast(buf orelse return 0))[0..cast(usize, len)];
    var done: usize = 0;
    while (done < dest.len) {
        const n = f.read(dest[done..]) catch {
            @memset(dest, 0);
            return -1;
        };
        if (n == 0) break;
        done += n;
    }
    return cast(c_int, done);
}

pub export fn PK3_Tell(f: *const File) c_long {
    return cast(c_long, f.out);
}

pub export fn PK3_Rewind(f: *File) void {
    f.reset();
}

pub export fn PK3_CloseFile(f: *File) void {
    closeFile(f);
}
