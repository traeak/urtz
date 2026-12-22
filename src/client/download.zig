//! Downloading a server's maps over HTTP(S).  Replaces code/client/cl_curl.c
//! and with it libcurl: the fetching is src/client/http.zig, on Zig's own
//! HTTP client; this is the client's side of it (cl_main.c decides what to
//! download, and asks here once a frame).  The file goes to <name>.tmp under
//! the home path and gets its name when it's whole.
//!
//! What changed from the libcurl one:
//!  - http and https only.  curl had every protocol it was built with, and
//!    the URL is the game server's to choose.
//!  - Disconnecting (ESC) stops the download.  It lost track of curl's
//!    handles and left the connection open.
//!  - A write FS_Write says failed ends the download; it was ignored.
//!  - Nothing arriving for a minute ends it too.
//!  - The file's handle is forgotten once closed: after an error the
//!    disconnect closed it a second time.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("client_c");
const http = @import("http.zig");
const milliseconds = @import("syscall.zig").milliseconds;

extern fn Com_Error(level: c_int, fmt: [*:0]const u8, ...) noreturn;
extern fn Com_Printf(fmt: [*:0]const u8, ...) void;
extern fn Com_DPrintf(fmt: [*:0]const u8, ...) void;

const stall_msec = 60000;

pub var transfer: ?*http.Transfer = null;
/// From the first file's start to the last one's end, so also between files
var active = false;
/// When something last arrived
var heard: c_int = 0;

fn release() void {
    if (transfer) |t| t.release();
    transfer = null;
}

/// CL_HTTP_Active: between a download's start and CL_HTTP_Stop
export fn CL_HTTP_Active() c.qboolean {
    return @intFromBool(active);
}

/// CL_HTTP_Stop: gives up what's being downloaded.  Not the file, which is
/// the disconnect's to close.
export fn CL_HTTP_Stop() void {
    release();
    active = false;
}

/// CL_HTTP_BeginDownload
export fn CL_HTTP_BeginDownload(localName: [*:0]const u8, remoteURL: [*:0]const u8) void {
    const clc = &c.clc;
    // it's in one of va()'s two buffers, which others use meanwhile
    var url: [4096]u8 = undefined;
    c.Q_strncpyz(&url, remoteURL, url.len);
    clc.httpUsed = c.qtrue;
    Com_Printf("URL: %s\n", remoteURL);
    Com_DPrintf("***** CL_HTTP_BeginDownload *****\nLocalname: %s\nRemoteURL: %s\n****************************\n", localName, remoteURL);
    CL_HTTP_Stop();
    c.Q_strncpyz(&clc.downloadURL, &url, clc.downloadURL.len);
    c.Q_strncpyz(&clc.downloadName, localName, clc.downloadName.len);
    c.Com_sprintf(&clc.downloadTempName, clc.downloadTempName.len, "%s.tmp", localName);

    // for the ui
    c.Cvar_Set("cl_downloadName", localName);
    c.Cvar_Set("cl_downloadSize", "0");
    c.Cvar_Set("cl_downloadCount", "0");
    c.Cvar_SetValue("cl_downloadTime", cast(f32, c.cls.realtime));
    clc.downloadBlock = 0;
    clc.downloadCount = 0;
    clc.downloadSize = 0;

    clc.download = c.FS_SV_FOpenFileWrite(&clc.downloadTempName);
    if (clc.download == 0) {
        Com_Error(c.ERR_DROP, "CL_HTTP_BeginDownload: failed to open %s for writing\n", @as([*:0]const u8, @ptrCast(&clc.downloadTempName)));
    }
    var referer: [128]u8 = undefined;
    c.Com_sprintf(&referer, referer.len, "ioQ3://%s", c.NET_AdrToString(clc.serverAddress));
    transfer = http.Transfer.start(std.mem.sliceTo(&url, 0), std.mem.sliceTo(&referer, 0), c.Q3_VERSION) catch |err| {
        Com_Error(c.ERR_DROP, "CL_HTTP_BeginDownload: couldn't start (%s)\n", @errorName(err).ptr);
    };
    active = true;
    heard = milliseconds();

    if (clc.sv_allowDownload & c.DLF_NO_DISCONNECT == 0 and clc.httpDisconnected == 0) {
        c.CL_AddReliableCommand("disconnect");
        for (0..3) |_| c.CL_WritePacket();
        clc.httpDisconnected = c.qtrue;
    }
}

fn closeFile() void {
    c.FS_FCloseFile(c.clc.download);
    c.clc.download = 0;
}

fn fail(why: [*:0]const u8, status: u16) noreturn {
    closeFile();
    release();
    Com_Error(c.ERR_DROP, "Download Error: %s Code: %ld URL: %s", why, @as(c_long, status), @as([*:0]const u8, @ptrCast(&c.clc.downloadURL)));
}

fn toInt(n: anytype) c_int {
    return std.math.lossyCast(c_int, n);
}

/// CL_HTTP_PerformDownload: once a frame; what has arrived goes into the
/// file, and after the last of it the next download begins
export fn CL_HTTP_PerformDownload() void {
    const t = transfer orelse return;
    const clc = &c.clc;
    const state = t.state.load(.acquire); // before taking: then that's all of it
    const now = milliseconds();

    var got = false;
    while (true) {
        const bytes = t.peek();
        if (bytes.len == 0) break;
        if (c.FS_Write(bytes.ptr, toInt(bytes.len), clc.download) < toInt(bytes.len)) fail("couldn't write the file", 0);
        t.drop(bytes.len);
        got = true;
        if (state == .running and 8 << 20 < t.taken.load(.monotonic) - cast(usize, clc.downloadCount)) break; // the frame must end
    }
    const size = toInt(@max(0, t.size.load(.monotonic)));
    if (size != clc.downloadSize) {
        clc.downloadSize = size;
        c.Cvar_SetValue("cl_downloadSize", cast(f32, size));
    }
    if (got) {
        heard = now;
        clc.downloadCount = toInt(t.taken.load(.monotonic));
        c.Cvar_SetValue("cl_downloadCount", cast(f32, clc.downloadCount));
    }

    switch (state) {
        .running => if (stall_msec < now -% heard) fail("nothing arrived for a minute", 0),
        .failed => fail(http.describe(t.err), t.status),
        .done => {
            closeFile();
            release();
            c.FS_SV_Rename(&clc.downloadTempName, &clc.downloadName);
            clc.downloadRestart = c.qtrue;
            clc.downloadTempName[0] = 0;
            clc.downloadName[0] = 0;
            c.Cvar_Set("cl_downloadName", "");
            c.CL_NextDownload();
        },
    }
}
