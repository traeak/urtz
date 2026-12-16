//! Aggregate module for the native clip-model port.  Lets consumers import the
//! trace/patch/winding/generator/loader as one `cm` package instead of
//! reaching across directories.

pub const trace = @import("trace.zig");
pub const patch = @import("patch.zig");
pub const winding = @import("winding.zig");
pub const genpatch = @import("genpatch.zig");
pub const load = @import("load.zig");
pub const capsule = @import("capsule.zig");
pub const pointcontents = @import("pointcontents.zig");
