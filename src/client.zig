//! Root of the client-only Zig library: SDL3 platform layer (window, input,
//! audio), the SDL3 GPU renderer backend and the JPEG codec.
comptime {
    _ = @import("platform/root.zig");
    _ = @import("render/gpu.zig");
    _ = @import("jpeg");
}
