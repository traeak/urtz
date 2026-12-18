const std = @import("std");

/// The nearest int there is, when there is none for the float; NaN is 0.
pub fn toInt(f: anytype) c_int {
    return std.math.lossyCast(c_int, f);
}
