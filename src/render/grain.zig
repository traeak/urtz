//! The random numbers for the grain of r_textureDetail: grainOf in
//! shaders/q3.slang reads them, as working them out for each pixel took twice as
//! long on a slow graphics card.
const std = @import("std");

/// The table repeats after so many, each way
pub const size = 256;
/// Where the next layer of the third direction is in the same table (the
/// shader has this too)
pub const next = [2]usize{ 37, 17 };

/// Red: a random number from 0 to 255; green: that of the next layer, so that one
/// place in the table has both
pub fn fill(out: *[size * size][4]u8) void {
    var prng: std.Random.DefaultPrng = .init(1);
    for (out) |*p| p.* = .{ prng.random().int(u8), 0, 0, 255 };
    for (0..size) |y| for (0..size) |x| {
        out[y * size + x][1] = out[(y + next[1]) % size * size + (x + next[0]) % size][0];
    };
}
