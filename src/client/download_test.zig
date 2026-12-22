//! src/client/download.zig and http.zig against a web server in here, on
//! the loopback: whole files, with and without their length, redirects, and
//! what goes wrong (refusals, files cut short, a server that stops
//! answering, a full disk, disconnecting in the middle).  The engine is
//! test/download_stubs.c.
//!
//! DOWNLOAD_URL=https://... also fetches that, over the network, and prints
//! its size and SHA-256.
const std = @import("std");
const cast = @import("cast").cast;
const http = @import("http.zig");
const download = @import("download.zig");
const Io = std.Io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

comptime {
    _ = download;
}

extern fn dl_reset() void;
extern fn dl_disconnect() void;
extern fn dl_proxy(url: ?[*:0]const u8) void;
extern fn dl_begin(name: [*:0]const u8, url: [*:0]const u8) c_int;
extern fn dl_frame() c_int;
extern fn CL_HTTP_Active() c_int;
extern var dl_error: [8192]u8;
extern var dl_renamed: [2][1024]u8;
extern var dl_cvars: [4][1024]u8;
extern var dl_commands: [1024]u8;
extern var dl_data: [*]u8;
extern var dl_len: c_int;
extern var dl_open: c_int;
extern var dl_bad: c_int;
extern var dl_packets: c_int;
extern var dl_next: c_int;
extern var dl_restart_at_next: c_int;
extern var dl_fail_open: c_int;
extern var dl_fail_write: c_int;
extern var dl_now: c_int;

fn str(p: []const u8) []const u8 {
    return std.mem.sliceTo(p, 0);
}

/// The file's byte at i
fn byteAt(i: usize) u8 {
    return @truncate((i *% 0x9E3779B1) >> 13);
}

// ---- the server ---------------------------------------------------------------

var io: Io = undefined;
var server: Io.net.Server = undefined;
var port: u16 = 0;
var requests: std.atomic.Value(u32) = .init(0);
var bad_requests: std.atomic.Value(u32) = .init(0);

fn serve() void {
    while (true) {
        const stream = server.accept(io) catch return;
        const t = std.Thread.spawn(.{}, answer, .{stream}) catch return;
        t.detach();
    }
}

fn answer(stream: Io.net.Stream) void {
    defer stream.close(io);
    var out: [4096]u8 = undefined;
    var w = stream.writer(io, &out);
    respond(stream, &w.interface) catch return;
    w.interface.flush() catch return;
    stream.shutdown(io, .send) catch {};
}

fn sendBody(w: *Io.Writer, from: usize, to: usize) !void {
    for (from..to) |i| try w.writeByte(byteAt(i));
}

fn respond(stream: Io.net.Stream, w: *Io.Writer) !void {
    var in: [8192]u8 = undefined;
    var r = stream.reader(io, &in);
    var path_buf: [1024]u8 = undefined;
    var path: []const u8 = "";
    var agent = false;
    var referer = false;
    while (true) {
        const line = std.mem.trimEnd(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) break;
        if (path.len == 0) {
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            if (!std.mem.eql(u8, it.next().?, "GET")) return;
            const p = it.next().?;
            @memcpy(path_buf[0..p.len], p);
            path = path_buf[0..p.len];
        }
        if (std.ascii.eqlIgnoreCase(line, "user-agent: ioQ3 1.35")) agent = true;
        if (std.ascii.eqlIgnoreCase(line, "referer: ioQ3://127.0.0.1:27960")) referer = true;
    }
    _ = requests.fetchAdd(1, .monotonic);
    if (!agent or !referer) _ = bad_requests.fetchAdd(1, .monotonic);

    // as a proxy: for a host only it knows
    const elsewhere = "http://nowhere.invalid";
    if (std.mem.startsWith(u8, path, elsewhere)) path = path[elsewhere.len..];
    var it = std.mem.tokenizeScalar(u8, path, '/');
    const what = it.next() orelse "";
    const n = std.fmt.parseInt(usize, it.next() orelse "0", 10) catch 0;
    const eql = struct {
        fn eql(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.eql;
    if (eql(what, "file") or eql(what, "a%20b%E9.pk3")) {
        try w.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{n});
        try sendBody(w, 0, n);
    } else if (eql(what, "unsized")) { // to the connection's end
        try w.writeAll("HTTP/1.0 200 OK\r\n\r\n");
        try sendBody(w, 0, n);
    } else if (eql(what, "chunked") or eql(what, "chunkcut")) {
        try w.writeAll("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n");
        var at: usize = 0;
        while (at < n) {
            const k = @min(n - at, 1 + at % 7001);
            try w.print("{x}\r\n", .{k});
            try sendBody(w, at, at + k);
            try w.writeAll("\r\n");
            at += k;
        }
        if (eql(what, "chunked")) try w.writeAll("0\r\n\r\n");
    } else if (eql(what, "short")) { // less than it says
        try w.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{n});
        try sendBody(w, 0, n / 2);
    } else if (eql(what, "stuck")) { // half of it, then nothing
        try w.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{n});
        try sendBody(w, 0, n / 2);
        try w.flush();
        _ = r.interface.discardRemaining() catch {}; // until the client goes
    } else if (eql(what, "silent")) {
        _ = r.interface.discardRemaining() catch {};
    } else if (eql(what, "redirect")) { // n times, then the file
        if (n == 0) {
            try w.writeAll("HTTP/1.1 302 Found\r\nLocation: /file/5000\r\nContent-Length: 3\r\n\r\nno\n");
        } else {
            try w.print("HTTP/1.1 301 Moved\r\nLocation: http://127.0.0.1:{d}/redirect/{d}\r\nContent-Length: 0\r\n\r\n", .{ port, n - 1 });
        }
    } else if (eql(what, "tofile")) {
        try w.writeAll("HTTP/1.1 302 Found\r\nLocation: file:///etc/passwd\r\nContent-Length: 0\r\n\r\n");
    } else if (eql(what, "garbage")) {
        try w.writeAll("what?\r\n\r\n");
    } else {
        try w.print("HTTP/1.1 {s} Sorry\r\nContent-Length: 6\r\n\r\nsorry\n", .{what});
    }
}

// ---- the client ---------------------------------------------------------------

fn nap() void {
    io.sleep(.fromMilliseconds(1), .awake) catch {};
}

fn url(buf: []u8, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "http://127.0.0.1:{d}/" ++ fmt, .{port} ++ args, 0) catch unreachable;
}

/// Frames until the download ends; its error, or none
fn finish() ![]const u8 {
    for (0..30000) |_| {
        if (dl_frame() != 0) return str(&dl_error);
        if (dl_next != 0) return "";
        nap();
    }
    return error.NeverEnded;
}

fn fetch(u: [*:0]const u8) ![]const u8 {
    dl_reset();
    if (dl_begin("q3ut4/ut4_map.pk3", u) != 0) return str(&dl_error);
    return finish();
}

/// Until that much is in the ring
fn arrived(n: usize) !void {
    for (0..20000) |_| {
        if (n <= download.transfer.?.put.load(.acquire)) return;
        nap();
    }
    return error.NotArrived;
}

/// No transfer is left once it has been given up, and no file open
fn settled() !void {
    try expectEqual(0, dl_bad);
    try expectEqual(0, dl_open);
    for (0..20000) |_| {
        if (http.live.load(.acquire) == 0) return;
        nap();
    }
    return error.TransferLeft;
}

fn expectFile(n: usize) !void {
    try expectEqual(n, cast(usize, dl_len));
    for (dl_data[0..n], 0..) |b, i| if (b != byteAt(i)) {
        std.debug.print("byte {d} of {d} differs\n", .{ i, n });
        return error.WrongData;
    };
    try expectEqualStrings("q3ut4/ut4_map.pk3.tmp", str(&dl_renamed[0]));
    try expectEqualStrings("q3ut4/ut4_map.pk3", str(&dl_renamed[1]));
    try expectEqual(1, dl_next);
    try expectEqual(1, dl_restart_at_next);
    try expectEqualStrings("", str(&dl_cvars[0]));
    try expectEqualStrings("4321", str(&dl_cvars[3]));
    try expectEqualStrings("disconnect", str(&dl_commands));
    try expectEqual(3, dl_packets);
    try expectEqual(1, CL_HTTP_Active()); // until the last file's end (cl_main.c)
    try settled();
}

fn expectError(u: [*:0]const u8, why: []const u8, code: u16) !void {
    var want: [2048]u8 = undefined;
    const got = try fetch(u);
    try expectEqualStrings(try std.fmt.bufPrint(&want, "Download Error: {s} Code: {d} URL: {s}", .{ why, code, u }), got);
    try expectEqualStrings("", str(&dl_renamed[0]));
    try expectEqual(0, dl_next);
    try expectEqual(0, CL_HTTP_Active());
    try settled();
}

test "downloads" {
    var threaded: Io.Threaded = .init(std.heap.c_allocator, .{});
    io = threaded.io();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    server = try address.listen(io, .{});
    port = server.socket.address.getPort();
    (try std.Thread.spawn(.{}, serve, .{})).detach(); // for as long as the test runs
    var buf: [2048]u8 = undefined;
    var num: [32]u8 = undefined;
    dl_proxy(null);

    // whole files, around the ring's size and far past it
    for ([_]usize{ 0, 1, 777, 100_000, (1 << 20) - 1, 1 << 20, (1 << 20) + 1, 5_000_011 }) |n| {
        try expectEqualStrings("", try fetch(url(&buf, "file/{d}", .{n})));
        try expectFile(n);
        const size = try std.fmt.bufPrint(&num, "{d}", .{n});
        try expectEqualStrings(size, str(&dl_cvars[1]));
        try expectEqualStrings(size, str(&dl_cvars[2]));
        try expectEqualStrings("", try fetch(url(&buf, "chunked/{d}", .{n})));
        try expectFile(n);
        try expectEqualStrings("0", str(&dl_cvars[1])); // not known
        try expectEqualStrings("", try fetch(url(&buf, "unsized/{d}", .{n})));
        try expectFile(n);
    }
    try expectEqualStrings("", try fetch(url(&buf, "redirect/4", .{})));
    try expectFile(5000);
    try expectEqualStrings("", try fetch(url(&buf, "a b\xe9.pk3/300", .{})));
    try expectFile(300);
    // as servers have it set: no scheme
    try expectEqualStrings("", try fetch(try std.fmt.bufPrintSentinel(&buf, "127.0.0.1:{d}/file/300", .{port}, 0)));
    try expectFile(300);

    if (@import("builtin").os.tag != .windows) { // through a proxy
        dl_proxy(url(&buf, "", .{}));
        defer dl_proxy(null);
        try expectEqualStrings("", try fetch("http://nowhere.invalid/file/300"));
        try expectFile(300);
    }

    // refused, broken, not for us
    try expectError(url(&buf, "404", .{}), "the server refused it", 404);
    try expectError(url(&buf, "500", .{}), "the server refused it", 500);
    try expectError(url(&buf, "redirect/5", .{}), "too many redirects", 0);
    try expectError(url(&buf, "short/100000", .{}), "the connection closed before the end", 0);
    try expectError(url(&buf, "short/3000000", .{}), "the connection closed before the end", 0);
    try expectError(url(&buf, "tofile", .{}), "only http and https URLs are supported", 0);
    try expectError("file:///etc/passwd", "only http and https URLs are supported", 0);
    try expectError("ftp://127.0.0.1/a.pk3", "only http and https URLs are supported", 0);
    for ([_][*:0]const u8{ "http://", "", "http://127.0.0.1:99999/a", url(&buf, "chunkcut/20000", .{}), url(&num, "garbage", .{}) }) |u| {
        try expect(std.mem.startsWith(u8, try fetch(u), "Download Error: "));
        try settled();
    }
    { // nobody listens
        var gone = try address.listen(io, .{});
        const p = gone.socket.address.getPort();
        gone.deinit(io);
        try expectError(try std.fmt.bufPrintSentinel(&buf, "http://127.0.0.1:{d}/a.pk3", .{p}, 0), "the connection was refused", 0);
    }

    // the disk
    dl_reset();
    dl_fail_open = 1;
    try expectEqual(1, dl_begin("a", url(&buf, "file/10", .{})));
    try expectEqualStrings("CL_HTTP_BeginDownload: failed to open a.tmp for writing\n", str(&dl_error));
    try settled();
    dl_reset();
    try expectEqual(0, dl_begin("a", url(&buf, "file/3000000", .{})));
    dl_fail_write = 1;
    try expect(std.mem.startsWith(u8, try finish(), "Download Error: couldn't write the file Code: 0"));
    try settled();

    // a server that stops answering: a minute, by the engine's clock
    for ([_][*:0]const u8{ url(&buf, "stuck/200000", .{}), url(&num, "silent", .{}) }, [_]c_int{ 100000, 0 }) |u, n| {
        dl_reset();
        dl_now = std.math.maxInt(c_int) - 1000; // and past its end
        try expectEqual(0, dl_begin("a", u));
        for (0..20000) |_| {
            try expectEqual(0, dl_frame());
            if (dl_len == n) break;
            nap();
        }
        try expectEqual(n, dl_len);
        dl_now +%= 60000;
        try expectEqual(0, dl_frame());
        dl_now +%= 1;
        try expectEqual(1, dl_frame());
        try expect(std.mem.startsWith(u8, str(&dl_error), "Download Error: nothing arrived for a minute"));
        try settled();
    }

    // slow, but something arrives within each minute
    dl_reset();
    try expectEqual(0, dl_begin("a", url(&buf, "stuck/200000", .{})));
    try arrived(100000);
    dl_now +%= 50000;
    try expectEqual(0, dl_frame());
    try expectEqual(100000, dl_len);
    dl_now +%= 50000;
    try expectEqual(0, dl_frame());
    // another one begun over it (its file closed): nothing is left of it
    dl_open = 0;
    c.clc.download = 0;
    try expectEqual(0, dl_begin("b", url(&buf, "file/30", .{})));
    try expectEqualStrings("", try finish());
    try expectEqual(30, dl_len);
    try settled();

    // the game stops for a while: the ring fills up, and waits
    dl_reset();
    try expectEqual(0, dl_begin("q3ut4/ut4_map.pk3", url(&buf, "file/3000000", .{})));
    try arrived(http.ring_size);
    for (0..50) |_| nap();
    try expectEqual(http.ring_size, download.transfer.?.put.load(.acquire));
    try expectEqualStrings("", try finish());
    try expectFile(3000000);

    // disconnecting in the middle: at once, and nothing is left of it
    for ([_][*:0]const u8{ url(&buf, "stuck/200000", .{}), url(&num, "silent", .{}) }, 0..) |u, i| {
        dl_reset();
        try expectEqual(0, dl_begin("a", u));
        for (0..i * 20) |_| nap();
        try expectEqual(0, dl_frame());
        const t0 = Io.Timestamp.now(io, .awake);
        dl_disconnect();
        try expect(t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds() < 1000);
        try expectEqual(0, CL_HTTP_Active());
        try expectEqual(0, dl_frame()); // nothing to do
        try settled();
    }
    // a server that lets its clients stay connected isn't left
    dl_reset();
    c.clc.sv_allowDownload = c.DLF_NO_DISCONNECT;
    try expectEqual(0, dl_begin("a", url(&buf, "file/10", .{})));
    try expectEqualStrings("", try finish());
    try expectEqualStrings("", str(&dl_commands));
    try expectEqual(0, dl_packets);
    try settled();
    // the second of two files says nothing more to it
    dl_reset();
    try expectEqual(0, dl_begin("a", url(&buf, "file/10", .{})));
    try expectEqualStrings("", try finish());
    dl_next = 0;
    try expectEqual(0, dl_begin("b", url(&buf, "file/20", .{})));
    try expectEqualStrings("", try finish());
    try expectEqual(20, dl_len);
    try expectEqual(3, dl_packets);
    try settled();

    try expectEqual(0, bad_requests.load(.monotonic));
    std.debug.print("downloads: {d} requests\n", .{requests.load(.monotonic)});

    if (std.c.getenv("DOWNLOAD_URL")) |u| {
        // a host there isn't, and giving up while it's looked for
        try expect(std.mem.startsWith(u8, try fetch("http://nowhere.invalid/a.pk3"), "Download Error: "));
        std.debug.print("{s}\n", .{str(&dl_error)});
        try settled();
        dl_reset();
        try expectEqual(0, dl_begin("a", "http://nowhere.invalid/a.pk3"));
        dl_disconnect();
        try settled();
        const t0 = Io.Timestamp.now(io, .awake);
        dl_reset();
        var err: []const u8 = "";
        if (dl_begin("q3ut4/ut4_map.pk3", u) != 0) err = str(&dl_error);
        while (err.len == 0 and dl_next == 0) : (nap()) { // however long it takes
            if (dl_frame() != 0) err = str(&dl_error);
        }
        std.debug.print("{d} ms\n", .{t0.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds()});
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(dl_data[0..cast(usize, dl_len)], &sum, .{});
        std.debug.print("{s}: \"{s}\", {d} bytes, {x}\n", .{ u, err, dl_len, &sum });
        try settled();
    }
}

const c = @import("client_c");

test {
    _ = http;
}
