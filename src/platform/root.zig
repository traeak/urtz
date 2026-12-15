//! SDL3 platform layer for the client (window, GL context, input, audio).
//! Replaces code/unix/sdl_glimp.c and code/unix/sdl_snd.c; links into the
//! client only, so the dedicated server stays SDL-free.
comptime {
    _ = @import("video.zig");
    _ = @import("input.zig");
    _ = @import("audio.zig");
}
