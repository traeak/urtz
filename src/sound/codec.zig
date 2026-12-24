//! Sound file decoding: Zig replacement for code/client/snd_codec.c,
//! snd_codec_wav.c and snd_codec_ogg.c.  The mixer (src/sound/mixer.zig)
//! loads whole sounds with S_CodecLoad and reads music with the
//! S_Codec*Stream calls.
//!
//! A name with an extension goes to the codec for it (.wav, .ogg); a name
//! without one goes to the first codec whose name.ext exists, Ogg Vorbis
//! first.  WAV is read here; Ogg Vorbis is decoded by libvorbisfile
//! (-Dvorbis=false leaves it out), reading through the engine's FS.
//!
//! Differences from the C, each also made in the C that src/sound/
//! codec_test.zig compares against (code/client/snd_codec*.c):
//! - A name of 64 or more characters is cut to 63 (strncpy left it
//!   unterminated), and an empty name has no codec (the C read the byte
//!   before it, looking for an extension).
//! - A WAV header cut short reads 0 for the missing fields (the C used
//!   whatever was on the stack).
//! - A WAV with no channels, or a negative count, is refused (the C
//!   divided by zero, or gave a negative sample count).
//! - A WAV with no samples a second, or fewer, is refused (the mixer divided
//!   by it, and wrote the sound past its memory), and so is one whose
//!   "fmt " chunk is too short for what is read from it.
//! - The pad byte of an odd "fmt " chunk is skipped (the C looked for the
//!   next chunk a byte early, and didn't find it).
//! - A WAV data chunk longer than what is left of the file is cut to what
//!   is there (the C asked the zone for the length it claimed: up to 2 GB,
//!   a fatal error).
//! - An odd chunk length of 2^31-1 is skipped with its pad byte (the C's
//!   PAD overflowed into a negative seek, fatal in a pk3).
//! - A read of 0 bytes or fewer from a WAV stream reads nothing (the C
//!   moved its position back).
//! - Ogg seeks go to an absolute offset, clamped to the file, and succeed
//!   whenever FS_Seek doesn't return a negative value: in a pk3, FS_Seek
//!   returns the offset, which the C took for a failure and then lost
//!   track of the position; and a relative seek back was fatal in a pk3.
//! - The Ogg read callback clears errno when it reads (vorbisfile takes a
//!   read of 0 with errno set for an error, and the C left errno as it
//!   was).
//! - An Ogg stream whose length is unknown (ov_pcm_total < 0) or whose
//!   decoded size doesn't fit an int is refused (the C went on with a
//!   negative or wrapped size).
//! - A whole Ogg sound is decoded before it goes in the zone, and its info
//!   gives what was decoded: the C asked the zone for the length the file
//!   claims, which a damaged last page can make up (fatal past what the
//!   zone has), and left the part it couldn't decode as silence.
const std = @import("std");
const cast = @import("cast").cast;
const builtin = @import("builtin");
const options = @import("sound_options");
const vorbis = if (options.have_vorbis) @import("vorbis") else struct {};

pub const SndInfo = extern struct { rate: c_int, width: c_int, channels: c_int, samples: c_int, size: c_int, dataofs: c_int };
pub const SndStream = extern struct { codec: ?*const Codec, file: c_int, info: SndInfo, length: c_int, pos: c_int, ptr: ?*anyopaque };

const MAX_QPATH = 64;
const FS_SEEK_CUR = 0;
const FS_SEEK_SET = 2;

extern fn FS_FOpenFileRead(name: [*:0]const u8, file: ?*c_int, unique: c_int) c_int;
extern fn FS_Read(buffer: *anyopaque, len: c_int, f: c_int) c_int;
extern fn FS_Seek(f: c_int, offset: c_long, origin: c_int) c_int;
extern fn FS_FTell(f: c_int) c_int;
extern fn FS_FCloseFile(f: c_int) void;
extern fn FS_ReadFile(name: [*:0]const u8, buffer: ?*?*anyopaque) c_int;
extern fn Z_Malloc(size: c_int) ?*anyopaque;
extern fn Z_Free(p: ?*anyopaque) void;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;

pub const Codec = struct {
    ext: [:0]const u8,
    load: *const fn ([*:0]const u8, *SndInfo) ?*anyopaque,
    open: *const fn ([*:0]const u8) ?*SndStream,
    read: *const fn (*SndStream, c_int, *anyopaque) c_int,
    close: *const fn (*SndStream) void,
};

const wav_codec: Codec = .{ .ext = ".wav", .load = wavLoad, .open = wavOpen, .read = wavRead, .close = utilClose };
const ogg_codec: Codec = if (options.have_vorbis)
    .{ .ext = ".ogg", .load = ogg.load, .open = ogg.open, .read = ogg.read, .close = ogg.close }
else
    undefined;

/// The codecs in the order a name without an extension tries them: the
/// C registered WAV, then Ogg, each at the head of its list.
const all_codecs: []const *const Codec = if (options.have_vorbis) &.{ &ogg_codec, &wav_codec } else &.{&wav_codec};
var codecs: []const *const Codec = &.{};

// ---- names ------------------------------------------------------------------

/// The extension of the file name: from the first '.' after the last '/'.
/// As the C, the name's first character is never taken for the dot.
fn fileExtension(name: [:0]const u8) ?[:0]const u8 {
    var ext: ?usize = null;
    var i = name.len;
    while (1 < i) {
        i -= 1;
        if (name[i] == '/') break;
        if (name[i] == '.') ext = i;
    }
    return if (ext) |e| name[e..] else null;
}

/// Q_strncpyz into a MAX_QPATH buffer.
fn copyName(dst: *[MAX_QPATH:0]u8, src: [*:0]const u8) [:0]u8 {
    const s = std.mem.span(src);
    const n = @min(s.len, MAX_QPATH - 1);
    @memcpy(dst[0..n], s[0..n]);
    dst[n] = 0;
    return dst[0..n :0];
}

/// COM_DefaultExtension on a MAX_QPATH buffer: append ext unless the name
/// has one (a '.' after the last '/', not counting the first character),
/// cutting the result to 63 characters, and saying so, as Com_sprintf does.
fn defaultExtension(buf: *[MAX_QPATH:0]u8, len: usize, ext: [:0]const u8) [:0]u8 {
    var i = len;
    while (1 < i) {
        i -= 1;
        if (buf[i] == '/') break;
        if (buf[i] == '.') return buf[0..len :0];
    }
    if (MAX_QPATH <= len + ext.len)
        Com_Printf("Com_sprintf: Output length %d too short, require %d bytes.\n", @as(c_int, MAX_QPATH), cast(c_int, len + ext.len + 1));
    const n = @min(ext.len, MAX_QPATH - 1 - len);
    @memcpy(buf[len..][0..n], ext[0..n]);
    buf[len + n] = 0;
    return buf[0 .. len + n :0];
}

fn findCodec(name: [:0]const u8) ?*const Codec {
    if (name.len == 0) return null;
    const ext = fileExtension(name) orelse {
        // no extension: the first codec whose name.ext is there
        for (codecs) |codec| {
            var buf: [MAX_QPATH:0]u8 = undefined;
            const n = copyName(&buf, name.ptr);
            const fname = defaultExtension(&buf, n.len, codec.ext);
            if (FS_ReadFile(fname.ptr, null) != -1) return codec;
        }
        return null;
    };
    for (codecs) |codec| if (std.ascii.eqlIgnoreCase(ext, codec.ext)) return codec;
    return null;
}

/// The codec for the name and the name it opens (with its extension).
fn resolve(filename: [*:0]const u8, buf: *[MAX_QPATH:0]u8) ?struct { *const Codec, [:0]u8 } {
    const codec = findCodec(std.mem.span(filename)) orelse {
        Com_Printf("Unknown extension for %s\n", filename);
        return null;
    };
    const n = copyName(buf, filename);
    return .{ codec, defaultExtension(buf, n.len, codec.ext) };
}

// ---- the codec interface ----------------------------------------------------

pub export fn S_CodecInit() void {
    codecs = all_codecs;
}

pub export fn S_CodecShutdown() void {
    codecs = &.{};
}

pub export fn S_CodecLoad(filename: [*:0]const u8, info: *SndInfo) ?*anyopaque {
    var buf: [MAX_QPATH:0]u8 = undefined;
    const codec, const name = resolve(filename, &buf) orelse return null;
    return codec.load(name.ptr, info);
}

pub export fn S_CodecOpenStream(filename: [*:0]const u8) ?*SndStream {
    var buf: [MAX_QPATH:0]u8 = undefined;
    const codec, const name = resolve(filename, &buf) orelse return null;
    return codec.open(name.ptr);
}

pub export fn S_CodecCloseStream(stream: *SndStream) void {
    stream.codec.?.close(stream);
}

pub export fn S_CodecReadStream(stream: *SndStream, bytes: c_int, buffer: *anyopaque) c_int {
    return stream.codec.?.read(stream, bytes, buffer);
}

fn utilOpen(filename: [*:0]const u8, codec: *const Codec) ?*SndStream {
    var hnd: c_int = 0;
    const length = FS_FOpenFileRead(filename, &hnd, 1);
    if (hnd == 0) {
        Com_Printf("Can't read sound file %s\n", filename);
        return null;
    }
    const stream: *SndStream = @ptrCast(@alignCast(Z_Malloc(@sizeOf(SndStream)) orelse {
        FS_FCloseFile(hnd);
        return null;
    }));
    stream.codec = codec;
    stream.file = hnd;
    stream.length = length;
    return stream;
}

fn utilClose(stream: *SndStream) void {
    FS_FCloseFile(stream.file);
    Z_Free(stream);
}

// ---- WAV --------------------------------------------------------------------

fn getLittleLong(f: c_int) c_int {
    var v: c_int = 0;
    _ = FS_Read(&v, 4, f);
    return std.mem.littleToNative(c_int, v);
}

fn getLittleShort(f: c_int) c_short {
    var v: c_short = 0;
    _ = FS_Read(&v, 2, f);
    return std.mem.littleToNative(c_short, v);
}

/// The next chunk's name and length, or -1 at the end of the file.
fn readChunkInfo(f: c_int, name: *[4]u8) c_int {
    if (FS_Read(name, 4, f) != 4) return -1;
    const len = getLittleLong(f);
    if (len < 0) {
        Com_Printf("^3WARNING: Negative chunk length\n");
        return -1;
    }
    return len;
}

/// The length of the chunk's data (the file is left at its start), or -1.
fn findRIFFChunk(f: c_int, chunk: *const [4]u8) c_int {
    var name: [4]u8 = undefined;
    while (true) {
        const len = readChunkInfo(f, &name);
        if (len < 0) return -1;
        if (std.mem.eql(u8, &name, chunk)) return len;
        // not this one: skip it and its pad byte
        _ = FS_Seek(f, len, FS_SEEK_CUR);
        if (len & 1 != 0) _ = FS_Seek(f, 1, FS_SEEK_CUR);
    }
}

fn byteSwapRawSamples(samples: c_int, width: c_int, channels: c_int, data: [*]u8) void {
    if (width != 2 or builtin.cpu.arch.endian() == .little) return;
    const n: usize = cast(usize, @max(0, if (channels == 2) samples << 1 else samples));
    const s: [*]align(1) i16 = @ptrCast(data);
    for (0..n) |i| s[i] = @byteSwap(s[i]);
}

fn readRIFFHeader(file: c_int, length: c_int, info: *SndInfo) bool {
    // skip the RIFF WAVE header
    var dump: [12]u8 = undefined;
    _ = FS_Read(&dump, 12, file);

    var fmtlen = findRIFFChunk(file, "fmt ");
    if (fmtlen < 0) {
        Com_Printf("^1ERROR: Couldn't find \"fmt\" chunk\n");
        return false;
    }
    if (fmtlen < 16) {
        Com_Printf("^1ERROR: The \"fmt\" chunk is too short\n");
        return false;
    }
    _ = getLittleShort(file); // the format
    info.channels = getLittleShort(file);
    info.rate = getLittleLong(file);
    _ = getLittleLong(file);
    _ = getLittleShort(file);
    const bits: c_int = getLittleShort(file);
    if (bits < 8) {
        Com_Printf("^1ERROR: Less than 8 bit sound is not supported\n");
        return false;
    }
    if (info.channels <= 0) {
        Com_Printf("^1ERROR: %i channels is not supported\n", info.channels);
        return false;
    }
    if (info.rate <= 0) {
        Com_Printf("^1ERROR: %i samples a second is not supported\n", info.rate);
        return false;
    }
    info.width = @divTrunc(bits, 8);
    info.dataofs = 0;

    // skip the rest of the format chunk, and its pad byte
    if (16 < fmtlen) {
        fmtlen = fmtlen - 16 + (fmtlen & 1);
        _ = FS_Seek(file, fmtlen, FS_SEEK_CUR);
    }

    info.size = findRIFFChunk(file, "data");
    if (info.size < 0) {
        Com_Printf("^1ERROR: Couldn't find \"data\" chunk\n");
        return false;
    }
    // no more than the file holds
    const left = @max(0, length -% FS_FTell(file));
    if (left < info.size) info.size = left;
    info.samples = @divTrunc(@divTrunc(info.size, info.width), info.channels);
    return true;
}

fn wavLoad(filename: [*:0]const u8, info: *SndInfo) ?*anyopaque {
    var file: c_int = 0;
    const length = FS_FOpenFileRead(filename, &file, 1);
    if (file == 0) {
        Com_Printf("^1ERROR: Could not open \"%s\"\n", filename);
        return null;
    }
    if (!readRIFFHeader(file, length, info)) {
        FS_FCloseFile(file);
        Com_Printf("^1ERROR: Incorrect/unsupported format in \"%s\"\n", filename);
        return null;
    }
    const buffer = Z_Malloc(info.size) orelse {
        FS_FCloseFile(file);
        Com_Printf("^1ERROR: Out of memory reading \"%s\"\n", filename);
        return null;
    };
    _ = FS_Read(buffer, info.size, file);
    byteSwapRawSamples(info.samples, info.width, info.channels, @ptrCast(buffer));
    FS_FCloseFile(file);
    return buffer;
}

fn wavOpen(filename: [*:0]const u8) ?*SndStream {
    const stream = utilOpen(filename, &wav_codec) orelse return null;
    if (!readRIFFHeader(stream.file, stream.length, &stream.info)) {
        utilClose(stream);
        return null;
    }
    return stream;
}

fn wavRead(stream: *SndStream, bytes_in: c_int, buffer: *anyopaque) c_int {
    const remaining = stream.info.size -% stream.pos;
    if (remaining <= 0 or bytes_in <= 0) return 0;
    const bytes = @min(bytes_in, remaining);
    stream.pos += bytes;
    const samples = @divTrunc(@divTrunc(bytes, stream.info.width), stream.info.channels);
    _ = FS_Read(buffer, bytes, stream.file);
    byteSwapRawSamples(samples, stream.info.width, stream.info.channels, @ptrCast(buffer));
    return bytes;
}

// ---- Ogg Vorbis -------------------------------------------------------------

const ogg = if (options.have_vorbis) struct {
    const OggFile = vorbis.OggVorbis_File;
    const SAMPLEWIDTH = 2;
    const LOAD_CHUNK = 4096;

    fn streamOf(datasource: ?*anyopaque) ?*SndStream {
        return @ptrCast(@alignCast(datasource));
    }

    fn cbRead(ptr: ?*anyopaque, size: usize, nmemb: usize, datasource: ?*anyopaque) callconv(.c) usize {
        const errno = std.c._errno();
        errno.* = 0;
        const p = ptr orelse return 0;
        if (size == 0 or nmemb == 0) return 0;
        const stream = streamOf(datasource) orelse return 0;
        const want = std.math.mul(usize, size, nmemb) catch std.math.maxInt(c_int);
        const got = FS_Read(p, cast(c_int, @min(want, std.math.maxInt(c_int))), stream.file);
        stream.pos +%= got;
        const n: usize = cast(usize, @max(0, got));
        // a member read in part counts as read
        return n / size + @intFromBool(n % size != 0);
    }

    fn cbSeek(datasource: ?*anyopaque, offset: vorbis.ogg_int64_t, whence: c_int) callconv(.c) c_int {
        const stream = streamOf(datasource) orelse return -1;
        const base: i64 = switch (whence) {
            0 => 0, // SEEK_SET, SEEK_CUR and SEEK_END are 0, 1 and 2 in every C
            1 => stream.pos,
            2 => stream.length,
            else => return -1,
        };
        const target = std.math.add(i64, base, offset) catch return -1;
        if (target < 0) return -1;
        const pos: c_int = cast(c_int, @min(target, @max(0, stream.length)));
        if (FS_Seek(stream.file, pos, FS_SEEK_SET) < 0) return -1;
        stream.pos = pos;
        return 0;
    }

    fn cbClose(_: ?*anyopaque) callconv(.c) c_int {
        return 0; // closed in close()
    }

    fn cbTell(datasource: ?*anyopaque) callconv(.c) c_long {
        const stream = streamOf(datasource) orelse return -1;
        return stream.pos;
    }

    const callbacks: vorbis.ov_callbacks = .{ .read_func = cbRead, .seek_func = cbSeek, .close_func = cbClose, .tell_func = cbTell };

    fn fail(stream: *SndStream, vf: *OggFile, opened: bool) ?*SndStream {
        if (opened) _ = vorbis.ov_clear(vf);
        Z_Free(vf);
        utilClose(stream);
        return null;
    }

    fn open(filename: [*:0]const u8) ?*SndStream {
        const stream = utilOpen(filename, &ogg_codec) orelse return null;
        const vf: *OggFile = @ptrCast(@alignCast(Z_Malloc(@sizeOf(OggFile)) orelse {
            utilClose(stream);
            return null;
        }));
        if (vorbis.ov_open_callbacks(stream, vf, null, 0, callbacks) != 0) return fail(stream, vf, false);
        // seekable, one logical stream, with a known length
        if (vorbis.ov_seekable(vf) == 0 or vorbis.ov_streams(vf) != 1) return fail(stream, vf, true);
        const vi_c = vorbis.ov_info(vf, 0);
        if (vi_c == null) return fail(stream, vf, true);
        const vi: *vorbis.vorbis_info = @ptrCast(vi_c);
        const samples = vorbis.ov_pcm_total(vf, 0);
        if (samples < 0 or vi.channels <= 0) return fail(stream, vf, true);
        const size = std.math.mul(i64, samples, @as(i64, vi.channels) * SAMPLEWIDTH) catch return fail(stream, vf, true);
        if (std.math.maxInt(c_int) < size) return fail(stream, vf, true);
        stream.info = .{
            .rate = std.math.cast(c_int, vi.rate) orelse return fail(stream, vf, true),
            .width = SAMPLEWIDTH,
            .channels = vi.channels,
            .samples = cast(c_int, samples),
            .size = cast(c_int, size),
            .dataofs = 0,
        };
        stream.pos = 0; // from here, the position in the compressed file
        stream.ptr = vf;
        return stream;
    }

    fn close(stream: *SndStream) void {
        _ = vorbis.ov_clear(@ptrCast(@alignCast(stream.ptr)));
        Z_Free(stream.ptr);
        utilClose(stream);
    }

    fn read(stream: *SndStream, bytes: c_int, buffer: *anyopaque) c_int {
        if (bytes <= 0) return 0;
        const vf: *OggFile = @ptrCast(@alignCast(stream.ptr));
        const big: c_int = @intFromBool(builtin.cpu.arch.endian() == .big);
        var out: [*]u8 = @ptrCast(buffer);
        var done: c_int = 0;
        var left = bytes;
        var bitstream: c_int = 0;
        while (0 < left) {
            const c = vorbis.ov_read(vf, @ptrCast(out), left, big, SAMPLEWIDTH, 1, &bitstream);
            if (c <= 0) break;
            const n: c_int = cast(c_int, c);
            done += n;
            left -= n;
            out += cast(usize, n);
        }
        return done;
    }

    /// The whole file through the stream calls: decoded first, then put in
    /// the zone, as the length the stream claims (from the last page's
    /// granule position) may be made up.
    fn load(filename: [*:0]const u8, info: *SndInfo) ?*anyopaque {
        const stream = open(filename) orelse return null;
        defer close(stream);
        info.* = stream.info;
        const gpa = std.heap.c_allocator;
        var pcm: std.ArrayList(u8) = .empty;
        defer pcm.deinit(gpa);
        var chunk: [LOAD_CHUNK]u8 = undefined;
        while (pcm.items.len < cast(usize, info.size)) {
            const want: c_int = cast(c_int, @min(LOAD_CHUNK, cast(usize, info.size) - pcm.items.len));
            const got = read(stream, want, &chunk);
            if (got <= 0) break;
            pcm.appendSlice(gpa, chunk[0..cast(usize, got)]) catch return null;
        }
        if (pcm.items.len == 0) return null;
        info.size = cast(c_int, pcm.items.len);
        info.samples = @divTrunc(info.size, info.channels * SAMPLEWIDTH);
        const buffer = Z_Malloc(info.size) orelse return null;
        @memcpy(@as([*]u8, @ptrCast(buffer))[0..pcm.items.len], pcm.items);
        return buffer;
    }
} else struct {};
