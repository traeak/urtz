//! The collision model as one package, for code outside the engine (the
//! native qagame module, the QVM shim and their tests): the engine's own
//! ports of cm_load.c, cm_test.c, cm_trace.c and cm_patch.c, with host.zig
//! standing in for the engine services they call.  The world is load.cm,
//! as CM_LoadMap leaves it.
pub const load = @import("load.zig");
pub const query = @import("query.zig");
pub const boxtrace = @import("boxtrace.zig");
pub const patchcollide = @import("patchcollide.zig");
pub const host = @import("host.zig");

comptime {
    // Their exported C ABI (CM_*), which they call each other through.
    _ = load;
    _ = query;
    _ = boxtrace;
    _ = patchcollide;
    _ = host;
}
