//! An HTTP(S) GET in the background, for map downloads: a task of its own
//! fetches (std.http.Client, which blocks) into a ring that the main thread
//! empties once a frame.  The main thread never waits for it, nor when
//! giving one up: a lookup that can't be interrupted (getaddrinfo) would
//! freeze the game.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const gpa = std.heap.c_allocator;
pub const ring_size = 1 << 20;
const max_redirects = 5;

pub const State = enum(u8) { running, done, failed };

/// Transfers not freed yet (for the test)
pub var live: std.atomic.Value(u32) = .init(0);

/// Made on first use, and then kept
var threaded: ?Io.Threaded = null;

fn environ() std.process.Environ {
    return .{ .block = switch (builtin.os.tag) {
        .windows => .global,
        else => .{ .slice = std.mem.span(std.c.environ) },
    } };
}

pub const Transfer = struct {
    ring: [ring_size]u8,
    /// Bytes put into the ring and taken out of it since the start
    put: std.atomic.Value(usize),
    taken: std.atomic.Value(usize),
    /// What the server says is coming, -1 when it doesn't
    size: std.atomic.Value(i64),
    state: std.atomic.Value(State),
    /// Once failed: why, and the HTTP status if there was one
    err: anyerror,
    status: u16,

    url: []const u8,
    referer: []const u8,
    user_agent: []const u8,
    arena: std.heap.ArenaAllocator,
    io: Io,
    future: Io.Future(void),

    pub fn start(url: []const u8, referer: []const u8, user_agent: []const u8) !*Transfer {
        if (threaded == null) threaded = .init(gpa, .{ .environ = environ() });
        const t = try gpa.create(Transfer);
        errdefer gpa.destroy(t);
        t.put = .init(0);
        t.taken = .init(0);
        t.size = .init(-1);
        t.state = .init(.running);
        t.err = error.Unexpected;
        t.status = 0;
        t.arena = .init(gpa);
        errdefer t.arena.deinit();
        t.url = try cleanUrl(t.arena.allocator(), url);
        t.referer = try cleanHeader(t.arena.allocator(), referer);
        t.user_agent = try cleanHeader(t.arena.allocator(), user_agent);
        t.io = threaded.?.io();
        t.future = try t.io.concurrent(run, .{t});
        _ = live.fetchAdd(1, .monotonic);
        return t;
    }

    /// Gives it up (or, done, frees it) without waiting
    pub fn release(t: *Transfer) void {
        const thread = std.Thread.spawn(.{}, reap, .{t}) catch return reap(t);
        thread.detach();
    }

    fn reap(t: *Transfer) void {
        t.future.cancel(t.io);
        t.arena.deinit();
        gpa.destroy(t);
        _ = live.fetchSub(1, .release);
    }

    /// The next bytes there are, for the main thread; drop() them after
    pub fn peek(t: *Transfer) []const u8 {
        const taken = t.taken.load(.monotonic);
        const at = taken % ring_size;
        return t.ring[at..][0..@min(t.put.load(.acquire) - taken, ring_size - at)];
    }

    pub fn drop(t: *Transfer, n: usize) void {
        _ = t.taken.fetchAdd(n, .release);
    }

    fn run(t: *Transfer) void {
        if (t.fetch()) {
            t.state.store(.done, .release);
        } else |err| {
            t.err = err;
            t.state.store(.failed, .release);
        }
    }

    fn fetch(t: *Transfer) !void {
        const arena = t.arena.allocator();
        var client: std.http.Client = .{ .allocator = gpa, .io = t.io };
        defer client.deinit();
        // as curl did: http_proxy, https_proxy, all_proxy
        if (environ().createMap(arena)) |map| {
            client.initDefaultProxies(arena, &map) catch |err| switch (err) {
                error.Canceled => return err,
                else => {}, // one that makes no sense
            };
        } else |_| {}

        const uri = try std.Uri.parse(t.url);
        var req = try client.request(.GET, uri, .{
            .keep_alive = false,
            .redirect_behavior = .init(max_redirects),
            .headers = .{
                .user_agent = .{ .override = t.user_agent },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = &.{.{ .name = "Referer", .value = t.referer }},
        });
        defer req.deinit();
        try req.sendBodiless();
        const redirects = try arena.alloc(u8, 16384);
        var res = try req.receiveHead(redirects);
        if (res.head.status.class() != .success) {
            t.status = @backingInt(res.head.status);
            return error.HttpStatus;
        }
        const length = res.head.content_length;
        if (length) |n| t.size.store(std.math.cast(i64, n) orelse return error.FileTooBig, .monotonic);

        const body = res.reader(&.{});
        var put: usize = 0;
        while (true) {
            const room = ring_size - (put - t.taken.load(.acquire));
            if (room == 0) { // the main thread is behind
                try t.io.sleep(.fromMilliseconds(1), .awake);
                continue;
            }
            const at = put % ring_size;
            var w: Io.Writer = .fixed(t.ring[at..][0..@min(room, ring_size - at)]);
            put += body.stream(&w, .limited(w.buffer.len)) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            t.put.store(put, .release);
        }
        if (length) |n| if (put != n) return error.CutShort;
    }
};

/// The URL as a request can have it: with a scheme (curl took one without
/// for http), and what may not be in a URL (blanks, controls, bytes past
/// ASCII) escaped
fn cleanUrl(arena: std.mem.Allocator, url: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = url;
    if (std.mem.find(u8, url, "://")) |n| {
        for (url[0..n]) |ch| try out.append(arena, std.ascii.toLower(ch));
        rest = url[n..];
    } else {
        try out.appendSlice(arena, "http://");
    }
    for (rest) |ch| switch (ch) {
        0...' ', '"', '<', '>', '\\', '^', '`', '{', '|', '}', 0x7f...0xff => try out.print(arena, "%{X:0>2}", .{ch}),
        else => try out.append(arena, ch),
    };
    return out.items;
}

/// A header's value: without line ends, which would make another header
fn cleanHeader(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, value);
    for (out) |*ch| {
        if (ch.* < ' ' or ch.* == 0x7f) ch.* = ' ';
    }
    return out;
}

/// Why a transfer failed, for people
pub fn describe(err: anyerror) [:0]const u8 {
    return switch (err) {
        error.HttpStatus => "the server refused it",
        error.CutShort, error.HttpRequestTruncated => "the connection closed before the end",
        error.ReadFailed, error.WriteFailed, error.HttpConnectionClosing => "the connection was lost",
        error.UnknownHostName, error.NameServerFailure => "the host wasn't found",
        error.ConnectionRefused => "the connection was refused",
        error.TlsInitializationFailed => "no secure connection (TLS)",
        error.CertificateBundleLoadFailure => "the system's certificates couldn't be read",
        error.TooManyHttpRedirects => "too many redirects",
        error.UnsupportedUriScheme => "only http and https URLs are supported",
        else => @errorName(err),
    };
}

test cleanUrl {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "http://a.b/c.pk3", "http://a.b/c.pk3" },
        .{ "HTTPS://a.b/c%20d.pk3?x=1&y", "https://a.b/c%20d.pk3?x=1&y" },
        .{ "a.b/c d\xe9.pk3", "http://a.b/c%20d%E9.pk3" },
        .{ "http://a/\r\nHost: b", "http://a/%0D%0AHost:%20b" },
        .{ "", "http://" },
    }) |x| try std.testing.expectEqualStrings(x[1], try cleanUrl(arena.allocator(), x[0]));
}
