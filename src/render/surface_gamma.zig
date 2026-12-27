//! r_fastGamma: r_gamma in the colour of each surface, as it's drawn, instead of
//! in the finished picture.  What of it can be decided without a graphics card;
//! the colours are q3.slang's (fsGamma).
const std = @import("std");

/// What r_gamma has to do to a colour depends on what it is blended with, and
/// how
pub const Blended = enum(i32) {
    /// not at all, or multiplied; and all that there is no better way for
    other,
    /// twice the product of both
    doubled,
    /// what is there is multiplied by one more than it, as dynamic lights do
    brightens,
    /// or by what it lacks of white, as marks do
    dims,
    /// by its alpha
    over,
    /// added, by its alpha or as it is
    adds_alpha,
    adds,

    /// `bf` has the GPU_BF_*.  `keep_alpha`: the alpha in the scene is used
    /// again, and has to stay as it is without r_fastGamma
    pub fn of(comptime bf: type, src: c_int, dst: c_int, keep_alpha: bool) Blended {
        return switch (src) {
            bf.GPU_BF_DST_COLOR => switch (dst) {
                bf.GPU_BF_SRC_COLOR => .doubled,
                bf.GPU_BF_ONE => .brightens,
                else => .other,
            },
            bf.GPU_BF_ZERO => if (dst == bf.GPU_BF_ONE_MINUS_SRC_COLOR) .dims else .other,
            bf.GPU_BF_SRC_ALPHA => if (keep_alpha) .other else switch (dst) {
                bf.GPU_BF_ONE_MINUS_SRC_ALPHA => .over,
                bf.GPU_BF_ONE => .adds_alpha,
                else => .other,
            },
            bf.GPU_BF_ONE => if (dst == bf.GPU_BF_ONE) .adds else .other,
            else => .other,
        };
    }
};

/// 1 / `gamma` if that is all that the ramps do (they can have overbright bits
/// too), and it makes the picture brighter; else 1
pub fn exponent(gamma: f32, ramps: [3][*]const u8) f32 {
    if (!(1 < gamma and gamma <= 3)) return 1;
    for (0..256) |i| {
        const x = 255 * std.math.pow(f32, @as(f32, @floatFromInt(i)) / 255, 1 / gamma);
        for (ramps) |ramp| if (1 < @abs(@as(f32, @floatFromInt(ramp[i])) - x)) return 1;
    }
    return 1 / gamma;
}

const testing = std.testing;

/// As R_SetColorMappings makes them
fn testRamp(gamma: f32, overbright: u3) [256]u8 {
    var ramp: [256]u8 = undefined;
    for (&ramp, 0..) |*v, i| {
        const x: u32 = @intFromFloat(255 * std.math.pow(f32, @as(f32, @floatFromInt(i)) / 255, 1 / gamma) + 0.5);
        v.* = @intCast(@min(x << overbright, 255));
    }
    return ramp;
}

test "only ramps that are r_gamma, and brighten" {
    for ([_]f32{ 1.2, 1.75, 3 }) |gamma| {
        const ramp = testRamp(gamma, 0);
        try testing.expectEqual(1 / gamma, exponent(gamma, @splat(&ramp)));
        // the cvar has changed, and the ramps not yet
        try testing.expectEqual(1, exponent(gamma - 0.15, @splat(&ramp)));
        const bright = testRamp(gamma, 1);
        try testing.expectEqual(1, exponent(gamma, @splat(&bright)));
        try testing.expectEqual(1, exponent(gamma, .{ &ramp, &ramp, &bright }));
    }
    for ([_]f32{ 1, 0.5, 0.8 }) |gamma| try testing.expectEqual(1, exponent(gamma, @splat(&testRamp(gamma, 0))));
    try testing.expectEqual(1, exponent(std.math.nan(f32), @splat(&testRamp(1, 0))));
}

test "how it is blended" {
    const bf = struct {
        const GPU_BF_ZERO = 0;
        const GPU_BF_ONE = 1;
        const GPU_BF_SRC_COLOR = 2;
        const GPU_BF_ONE_MINUS_SRC_COLOR = 3;
        const GPU_BF_SRC_ALPHA = 4;
        const GPU_BF_ONE_MINUS_SRC_ALPHA = 5;
        const GPU_BF_DST_COLOR = 6;
    };
    const Case = struct { c_int, c_int, Blended, Blended };
    for ([_]Case{
        .{ bf.GPU_BF_ONE, bf.GPU_BF_ZERO, .other, .other },
        .{ bf.GPU_BF_DST_COLOR, bf.GPU_BF_ZERO, .other, .other },
        .{ bf.GPU_BF_ZERO, bf.GPU_BF_SRC_COLOR, .other, .other },
        .{ bf.GPU_BF_DST_COLOR, bf.GPU_BF_SRC_COLOR, .doubled, .doubled },
        .{ bf.GPU_BF_DST_COLOR, bf.GPU_BF_ONE, .brightens, .brightens },
        .{ bf.GPU_BF_ZERO, bf.GPU_BF_ONE_MINUS_SRC_COLOR, .dims, .dims },
        .{ bf.GPU_BF_ONE, bf.GPU_BF_ONE, .adds, .adds },
        // these change the alpha
        .{ bf.GPU_BF_SRC_ALPHA, bf.GPU_BF_ONE_MINUS_SRC_ALPHA, .over, .other },
        .{ bf.GPU_BF_SRC_ALPHA, bf.GPU_BF_ONE, .adds_alpha, .other },
    }) |case| {
        try testing.expectEqual(case[2], Blended.of(bf, case[0], case[1], false));
        try testing.expectEqual(case[3], Blended.of(bf, case[0], case[1], true));
    }
}
