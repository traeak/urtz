//! MD4 block checksum: Zig replacement for code/qcommon/md4.c.
//!
//! Exports `Com_BlockChecksum` with the exact C ABI and output of the legacy
//! implementation. That output feeds pure-server pk3 checksums and network
//! compatibility, so it must stay bit-identical, including the legacy quirks:
//!   * a zero-length input runs the padding/tail step twice;
//!   * the message length is a 32-bit byte count, so the bit length is
//!     truncated to 32 bits (upper length word is always zero).
const std = @import("std");
const cast = @import("cast").cast;

const Md4 = struct {
    a: u32 = 0x67452301,
    b: u32 = 0xefcdab89,
    c: u32 = 0x98badcfe,
    d: u32 = 0x10325476,
    total_n: u32 = 0,

    const r2_order = [16]u4{ 0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15 };
    const r3_order = [16]u4{ 0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15 };
    const r1_shift = [4]u5{ 3, 7, 11, 19 };
    const r2_shift = [4]u5{ 3, 5, 9, 13 };
    const r3_shift = [4]u5{ 3, 9, 11, 15 };

    fn block(self: *Md4, in: *const [64]u8) void {
        var x: [16]u32 = undefined;
        for (&x, 0..) |*w, i| w.* = std.mem.readInt(u32, in[i * 4 ..][0..4], .little);

        var s = [4]u32{ self.a, self.b, self.c, self.d };
        // Each step updates one of a,b,c,d in rotation: a, d, c, b.
        inline for (0..16) |i| {
            const j = (4 - i % 4) % 4;
            const b = s[(j + 1) % 4];
            const c = s[(j + 2) % 4];
            const d = s[(j + 3) % 4];
            s[j] = std.math.rotl(u32, s[j] +% ((b & c) | (~b & d)) +% x[i], r1_shift[i % 4]);
        }
        inline for (0..16) |i| {
            const j = (4 - i % 4) % 4;
            const b = s[(j + 1) % 4];
            const c = s[(j + 2) % 4];
            const d = s[(j + 3) % 4];
            s[j] = std.math.rotl(u32, s[j] +% ((b & c) | (b & d) | (c & d)) +% x[r2_order[i]] +% 0x5A827999, r2_shift[i % 4]);
        }
        inline for (0..16) |i| {
            const j = (4 - i % 4) % 4;
            const b = s[(j + 1) % 4];
            const c = s[(j + 2) % 4];
            const d = s[(j + 3) % 4];
            s[j] = std.math.rotl(u32, s[j] +% (b ^ c ^ d) +% x[r3_order[i]] +% 0x6ED9EBA1, r3_shift[i % 4]);
        }

        self.a +%= s[0];
        self.b +%= s[1];
        self.c +%= s[2];
        self.d +%= s[3];
    }

    fn tail(self: *Md4, in: []const u8) void {
        var buf: [128]u8 = @splat(0);
        self.total_n +%= @truncate(in.len);
        const bits: u32 = self.total_n *% 8;
        @memcpy(buf[0..in.len], in);
        buf[in.len] = 0x80;
        if (in.len <= 55) {
            std.mem.writeInt(u32, buf[56..60], bits, .little);
            self.block(buf[0..64]);
        } else {
            std.mem.writeInt(u32, buf[120..124], bits, .little);
            self.block(buf[0..64]);
            self.block(buf[64..128]);
        }
    }

    fn update(self: *Md4, data: []const u8) void {
        var in = data;
        if (in.len == 0) self.tail(in); // legacy quirk, see file header
        while (64 <= in.len) {
            self.block(in[0..64]);
            in = in[64..];
            self.total_n +%= 64;
        }
        self.tail(in);
    }
};

pub fn blockChecksum(data: []const u8) u32 {
    var md: Md4 = .{};
    md.update(data);
    return md.a ^ md.b ^ md.c ^ md.d;
}

export fn Com_BlockChecksum(buffer: ?*const anyopaque, length: c_int) c_uint {
    if (length <= 0 or buffer == null) return blockChecksum(&.{});
    const p: [*]const u8 = @ptrCast(buffer.?);
    return blockChecksum(p[0..cast(usize, length)]);
}

// ---------------------------------------------------------------------------
// Differential test against the original C implementation (compiled into the
// test binary with its symbol renamed to ref_Com_BlockChecksum).
extern fn ref_Com_BlockChecksum(buffer: ?*const anyopaque, length: c_int) c_uint;

test "bit-identical to legacy md4.c" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const rand = prng.random();
    var buf: [4096]u8 = undefined;
    rand.bytes(&buf);

    var len: usize = 0;
    while (len <= 300) : (len += 1) {
        try std.testing.expectEqual(ref_Com_BlockChecksum(&buf, cast(c_int, len)), Com_BlockChecksum(&buf, cast(c_int, len)));
    }
    for (0..200) |_| {
        const l = rand.uintLessThan(usize, buf.len + 1);
        try std.testing.expectEqual(ref_Com_BlockChecksum(&buf, cast(c_int, l)), Com_BlockChecksum(&buf, cast(c_int, l)));
    }
}
