//! Recording video: Zig replacement for code/client/cl_avi.c.  Writes an
//! AVI file (RIFF, at most 2 GB each): the renderer's frames as Motion
//! JPEG or raw 24 bit pictures, the mixer's sound as 16 bit stereo PCM a
//! video frame at a time, and an index, kept in a file beside it
//! (<name>.index.dat) until the recording ends.  The client state comes
//! from code/client/client.h, translated by build.zig.
//!
//! The same as the C, which src/client/avi_test.zig compares against
//! (code/client/cl_avi.c with these bugs fixed the same way):
//!  - A write that FS_Write says failed dropped with the file still open;
//!    the drop disconnects, which closes the recording, which wrote and
//!    failed again: a recursive error, and the game was gone.  The
//!    recording is given up first now, its files closed, its buffers freed.
//!  - The sound's length in the header was its last chunk's (`=+`).
//!  - A name past 63 chars was cut, so that the index wasn't found at the
//!    end: no index, no lengths, and the index file left behind.
//!  - The two picture buffers leaked when the index couldn't be read back.
//!  - Sound left over from the last recording began the next one.
//!  - The size of a picture without compression didn't count that its rows
//!    are padded to 4 bytes (render/screenshot.zig pads them).
//!  - The two picture buffers came from the zone, whose size no setting
//!    changes in time: at 3440x1440 it had no room for them, and the game
//!    was gone.  They're the system's memory now, and without enough of it
//!    there's a message and no recording.
//!
//! Known and not fixed (the same in both): with glibc FS_Write misses a
//! full disk (fwrite counts bytes it lost), so that the file is cut short
//! and nothing says so; the frame that would pass 2 GB
//! is dropped, and the next file is called <name>_; a video frame's sound
//! must fit 44100 bytes, so at 44100 Hz under 4 frames a second loses most
//! or all of it (with a warning).
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;

/// dma_t (code/client/snd_local.h); the mixer's (src/sound/mixer.zig)
const Dma = extern struct {
    channels: c_int,
    samples: c_int,
    submission_chunk: c_int,
    samplebits: c_int,
    speed: c_int,
    buffer: ?[*]u8,
};
extern var dma: Dma;

const index_extension = ".index.dat";
const max_riff_chunks = 16;
const max_avi_buffer = 2048;
const pcm_buffer_size = 44100;
const wav_format_pcm = 1;

const AudioFormat = extern struct {
    rate: c_int,
    format: c_int,
    channels: c_int,
    bits: c_int,
    sampleSize: c_int,
    totalBytes: c_int,
};

/// aviFileData_t, laid out as the C's for the test
pub const FileData = extern struct {
    fileOpen: c.qboolean,
    f: c.fileHandle_t,
    fileName: [c.MAX_OSPATH]u8,
    fileSize: c_int,
    moviOffset: c_int,
    moviSize: c_int,
    idxF: c.fileHandle_t,
    numIndices: c_int,
    frameRate: c_int,
    framePeriod: c_int,
    width: c_int,
    height: c_int,
    numVideoFrames: c_int,
    maxRecordSize: c_int,
    motionJpeg: c.qboolean,
    audio: c.qboolean,
    a: AudioFormat,
    numAudioFrames: c_int,
    chunkStack: [max_riff_chunks]c_int,
    chunkStackTop: c_int,
    cBuffer: ?[*]u8,
    eBuffer: ?[*]u8,
};

pub var afd: FileData = std.mem.zeroes(FileData);

/// Where the picture buffers come from; the test has its own
pub var allocate: *const fn (usize) callconv(.c) ?*anyopaque = &std.c.malloc;
pub var free: *const fn (?*anyopaque) callconv(.c) void = &std.c.free;

var buffer: [max_avi_buffer]u8 = @splat(0);
var bufIndex: usize = 0;

var pcmCaptureBuffer: [pcm_buffer_size]u8 = @splat(0);
pub var bytesInBuffer: c_int = 0;

/// Closes the files and frees the buffers there are
fn release() void {
    afd.fileOpen = c.qfalse;
    if (0 < afd.idxF) c.FS_FCloseFile(afd.idxF);
    afd.idxF = 0;
    if (afd.cBuffer) |p| free(p);
    if (afd.eBuffer) |p| free(p);
    afd.cBuffer = null;
    afd.eBuffer = null;
    if (0 < afd.f) c.FS_FCloseFile(afd.f);
    afd.f = 0;
}

/// SafeFS_Write: all of it, or the recording is given up
fn writeFile(data: [*]const u8, len: c_int, f: c.fileHandle_t) void {
    if (c.FS_Write(data, len, f) < len) {
        release();
        Com_Error(c.ERR_DROP, "Failed to write avi file\n");
    }
}

/// What the buffer has, to the file
fn flush(f: c.fileHandle_t) void {
    writeFile(&buffer, cast(c_int, bufIndex), f);
}

fn putString(s: []const u8) void {
    @memcpy(buffer[bufIndex..][0..s.len], s);
    bufIndex += s.len;
}

fn put4(x: c_int) void {
    std.mem.writeInt(i32, buffer[bufIndex..][0..4], x, .little);
    bufIndex += 4;
}

fn put2(x: c_int) void {
    std.mem.writeInt(u16, buffer[bufIndex..][0..2], @truncate(@as(c_uint, @bitCast(x))), .little);
    bufIndex += 2;
}

fn startChunk(s: []const u8) void {
    afd.chunkStack[cast(usize, afd.chunkStackTop)] = cast(c_int, bufIndex);
    afd.chunkStackTop += 1;
    putString(s);
    put4(0);
}

/// The chunk's size, now that it's known.  Every chunk here is even.
fn endChunk() void {
    const end = bufIndex;
    afd.chunkStackTop -= 1;
    const start: usize = cast(usize, afd.chunkStack[cast(usize, afd.chunkStackTop)]);
    bufIndex = start + 4;
    put4(cast(c_int, end - start - 8));
    bufIndex = end;
}

/// CL_WriteAVIHeader: the file up to its first frame, into the buffer
fn writeHeader() void {
    const jpeg = afd.motionJpeg != 0;
    const pixels = afd.width *% afd.height;
    bufIndex = 0;
    afd.chunkStackTop = 0;

    startChunk("RIFF"); // its size is written at the end
    putString("AVI ");
    startChunk("LIST");
    putString("hdrl");
    putString("avih");
    put4(56); // "avih" "chunk" size
    put4(afd.framePeriod); // dwMicroSecPerFrame
    put4(afd.maxRecordSize *% afd.frameRate); // dwMaxBytesPerSec
    put4(0); // dwReserved1
    put4(0x110); // dwFlags bits HAS_INDEX and IS_INTERLEAVED
    put4(afd.numVideoFrames); // dwTotalFrames
    put4(0); // dwInitialFrame
    put4(if (afd.audio != 0) 2 else 1); // dwStreams
    put4(afd.maxRecordSize); // dwSuggestedBufferSize
    put4(afd.width); // dwWidth
    put4(afd.height); // dwHeight
    for (0..4) |_| put4(0); // dwReserved

    startChunk("LIST");
    putString("strl");
    putString("strh");
    put4(56); // "strh" "chunk" size
    putString("vids");
    if (jpeg) putString("MJPG") else put4(0); // BI_RGB
    put4(0); // dwFlags
    put4(0); // dwPriority
    put4(0); // dwInitialFrame
    put4(1); // dwTimescale
    put4(afd.frameRate); // dwDataRate
    put4(0); // dwStartTime
    put4(afd.numVideoFrames); // dwDataLength
    put4(afd.maxRecordSize); // dwSuggestedBufferSize
    put4(-1); // dwQuality
    put4(0); // dwSampleSize
    put2(0); // rcFrame
    put2(0);
    put2(afd.width);
    put2(afd.height);

    putString("strf");
    put4(40); // "strf" "chunk" size
    put4(40); // biSize
    put4(afd.width); // biWidth
    put4(afd.height); // biHeight
    put2(1); // biPlanes
    put2(24); // biBitCount
    if (jpeg) putString("MJPG") else put4(0); // biCompression
    // biSizeImage; without compression a row is a multiple of 4 bytes
    put4(if (jpeg) pixels else (afd.width *% 3 +% 3 & ~@as(c_int, 3)) *% afd.height);
    put4(0); // biXPelsPetMeter
    put4(0); // biYPelsPetMeter
    put4(0); // biClrUsed
    put4(0); // biClrImportant
    endChunk();

    if (afd.audio != 0) {
        const a = &afd.a;
        startChunk("LIST");
        putString("strl");
        putString("strh");
        put4(56); // "strh" "chunk" size
        putString("auds");
        put4(0); // FCC
        put4(0); // dwFlags
        put4(0); // dwPriority
        put4(0); // dwInitialFrame
        put4(a.sampleSize); // dwTimescale
        put4(a.sampleSize *% a.rate); // dwDataRate
        put4(0); // dwStartTime
        put4(@divTrunc(a.totalBytes, a.sampleSize)); // dwDataLength
        put4(0); // dwSuggestedBufferSize
        put4(-1); // dwQuality
        put4(a.sampleSize); // dwSampleSize
        for (0..4) |_| put2(0); // rcFrame

        putString("strf");
        put4(18); // "strf" "chunk" size
        put2(a.format); // wFormatTag
        put2(a.channels); // nChannels
        put4(a.rate); // nSamplesPerSec
        put4(a.sampleSize *% a.rate); // nAvgBytesPerSec
        put2(a.sampleSize); // nBlockAlign
        put2(a.bits); // wBitsPerSample
        put2(0); // cbSize
        endChunk();
    }
    endChunk();

    afd.moviOffset = cast(c_int, bufIndex);
    startChunk("LIST"); // its size is written at the end
    putString("movi");
}

/// CL_OpenAVIForWriting: a new file, ready for its frames
export fn CL_OpenAVIForWriting(fileName: [*:0]const u8) c.qboolean {
    if (afd.fileOpen != 0) return c.qfalse;
    afd = std.mem.zeroes(FileData);
    bytesInBuffer = 0;

    // not without a framerate
    const frameRate = c.cl_aviFrameRate.*.integer;
    if (frameRate <= 0) {
        Com_Printf(c.S_COLOR_RED ++ "cl_aviFrameRate must be >= 1\n");
        return c.qfalse;
    }

    afd.width = c.cls.glconfig.vidWidth;
    afd.height = c.cls.glconfig.vidHeight;
    const size = cast(usize, afd.width) * cast(usize, afd.height) * 4;
    afd.cBuffer = @ptrCast(allocate(size));
    afd.eBuffer = @ptrCast(allocate(size));
    if (afd.cBuffer == null or afd.eBuffer == null) {
        release();
        Com_Printf(c.S_COLOR_RED ++ "Not enough memory to record a video\n");
        return c.qfalse;
    }

    afd.f = c.FS_FOpenFileWrite(fileName);
    if (afd.f <= 0) {
        release();
        return c.qfalse;
    }
    afd.idxF = c.FS_FOpenFileWrite(c.va(@constCast("%s" ++ index_extension), fileName));
    if (afd.idxF <= 0) {
        release();
        return c.qfalse;
    }
    c.Q_strncpyz(&afd.fileName, fileName, afd.fileName.len);

    afd.frameRate = frameRate;
    afd.framePeriod = cast(c_int, @as(f32, 1000000.0) / cast(f32, frameRate));
    afd.motionJpeg = @intFromBool(c.cl_aviMotionJpeg.*.integer != 0);

    const a = &afd.a;
    a.rate = dma.speed;
    a.format = wav_format_pcm;
    a.channels = dma.channels;
    a.bits = dma.samplebits;
    a.sampleSize = @divTrunc(a.bits, 8) *% a.channels;

    if (@rem(a.rate, frameRate) != 0) {
        var suggest = frameRate;
        while (@rem(a.rate, suggest) != 0) suggest -= 1; // at 1 it ends
        Com_Printf(c.S_COLOR_YELLOW ++ "WARNING: cl_aviFrameRate is not a divisor of the audio rate, suggest %d\n", suggest);
    }

    if (c.Cvar_VariableIntegerValue("s_initsound") == 0) {
        afd.audio = c.qfalse;
    } else if (a.bits != 16 or a.channels != 2) {
        Com_Printf(c.S_COLOR_YELLOW ++ "WARNING: Audio format of %d bit/%d channels not supported", a.bits, a.channels);
        afd.audio = c.qfalse;
    } else {
        afd.audio = c.qtrue;
    }

    // not the real header yet, but the room it takes
    writeHeader();
    flush(afd.f);
    afd.fileSize = cast(c_int, bufIndex);

    bufIndex = 0;
    startChunk("idx1");
    flush(afd.idxF);

    afd.moviSize = 4; // for the "movi"
    afd.fileOpen = c.qtrue;
    return c.qtrue;
}

/// CL_CheckFileSize: with that much more and its index the file would pass
/// 2 GB: closed, and another one opened.  True if so.
fn nextFile(bytesToAdd: c_int) bool {
    const newFileSize: c_uint = @bitCast(afd.fileSize +% bytesToAdd +% afd.numIndices *% 16 +% 4);
    if (newFileSize <= std.math.maxInt(c_int)) return false;
    const kept = bytesInBuffer; // the sound so far goes on in the next one
    _ = CL_CloseAVI();
    _ = CL_OpenAVIForWriting(c.va(@constCast("%s_"), @as([*:0]const u8, @ptrCast(&afd.fileName))));
    bytesInBuffer = kept;
    return true;
}

/// A chunk of a stream's data into the file, padded to even, and its entry
/// into the index
fn writeChunk(id: *const [4]u8, flags: c_int, data: [*]const u8, size: c_int) void {
    const chunkOffset = afd.fileSize -% afd.moviOffset -% 8;
    const padding = size & 1;

    bufIndex = 0;
    putString(id);
    put4(size);
    flush(afd.f);
    writeFile(data, size, afd.f);
    writeFile(&[1]u8{0}, padding, afd.f);
    afd.fileSize +%= 8 + size + padding;
    afd.moviSize +%= 8 + size + padding;

    bufIndex = 0;
    putString(id); // dwIdentifier
    put4(flags); // dwFlags
    put4(chunkOffset); // dwOffset
    put4(size); // dwLength
    flush(afd.idxF);
    afd.numIndices +%= 1;
}

/// CL_WriteAVIVideoFrame: from the renderer, for each CL_TakeVideoFrame
export fn CL_WriteAVIVideoFrame(imageBuffer: [*]const u8, size: c_int) void {
    if (afd.fileOpen == 0) return;
    if (nextFile(8 + size + 2)) return; // header + contents + padding
    writeChunk("00dc", 0x10, imageBuffer, size); // all frames are keyframes
    afd.numVideoFrames += 1;
    afd.maxRecordSize = @max(afd.maxRecordSize, size);
}

/// CL_WriteAVIAudioFrame: from the mixer; kept until it's a frame's worth
export fn CL_WriteAVIAudioFrame(pcmBuffer: [*]const u8, size_in: c_int) void {
    if (afd.audio == 0 or afd.fileOpen == 0) return;
    if (nextFile(8 + bytesInBuffer + size_in + 2)) return;

    var size = size_in;
    if (pcm_buffer_size < bytesInBuffer + size) {
        Com_Printf(c.S_COLOR_YELLOW ++ "WARNING: Audio capture buffer overflow -- truncating\n");
        size = pcm_buffer_size - bytesInBuffer;
    }
    const n: usize = cast(usize, size);
    @memcpy(pcmCaptureBuffer[cast(usize, bytesInBuffer)..][0..n], pcmBuffer[0..n]);
    bytesInBuffer += size;

    const samples = @ceil(cast(f32, afd.a.rate) / cast(f32, afd.frameRate));
    if (bytesInBuffer < cast(c_int, samples) *% afd.a.sampleSize) return;
    writeChunk("01wb", 0, &pcmCaptureBuffer, bytesInBuffer);
    afd.numAudioFrames += 1;
    afd.a.totalBytes +%= bytesInBuffer;
    bytesInBuffer = 0;
}

/// CL_TakeVideoFrame: has the renderer hand over the frame it's drawing
export fn CL_TakeVideoFrame() void {
    if (afd.fileOpen == 0) return;
    c.re.TakeVideoFrame.?(afd.width, afd.height, afd.cBuffer, afd.eBuffer, afd.motionJpeg);
}

/// CL_CloseAVI: the index onto the end of the file, and the real header
export fn CL_CloseAVI() c.qboolean {
    if (afd.fileOpen == 0) return c.qfalse;
    afd.fileOpen = c.qfalse;

    _ = c.FS_Seek(afd.idxF, 4, c.FS_SEEK_SET);
    bufIndex = 0;
    put4(afd.numIndices *% 16);
    flush(afd.idxF);
    c.FS_FCloseFile(afd.idxF);
    afd.idxF = 0;

    const idxFileName = c.va(@constCast("%s" ++ index_extension), @as([*:0]const u8, @ptrCast(&afd.fileName)));
    var remainder = c.FS_FOpenFileRead(idxFileName, &afd.idxF, c.qtrue);
    if (remainder <= 0) {
        release();
        return c.qfalse;
    }
    while (0 < remainder) {
        const n = @min(remainder, max_avi_buffer);
        _ = c.FS_Read(&buffer, n, afd.idxF);
        writeFile(&buffer, n, afd.f);
        afd.fileSize +%= n;
        remainder -= n;
    }
    c.FS_FCloseFile(afd.idxF);
    afd.idxF = 0;
    c.FS_HomeRemove(idxFileName);

    // the real header
    _ = c.FS_Seek(afd.f, 0, c.FS_SEEK_SET);
    writeHeader();
    bufIndex = 4;
    put4(afd.fileSize -% 8); // "RIFF" size
    bufIndex = cast(usize, afd.moviOffset + 4); // past "LIST"
    put4(afd.moviSize);
    flush(afd.f);

    release();
    Com_Printf("Wrote %d:%d frames to %s\n", afd.numVideoFrames, afd.numAudioFrames, @as([*:0]const u8, @ptrCast(&afd.fileName)));
    return c.qtrue;
}

export fn CL_VideoRecording() c.qboolean {
    return afd.fileOpen;
}
