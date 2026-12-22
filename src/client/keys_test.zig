//! src/client/keys.zig and src/client/console.zig against
//! code/client/cl_keys.c and cl_console.c (built with their functions,
//! globals, the client state and the cvars they read renamed ref_* by
//! test/keys_ref.c, their bugs fixed as the Zig's headers say): both run the
//! same random scenarios (test/keys_ref_stubs.c: key and char events in
//! every catcher and connection state, through the console line, its
//! history and completion, the chat line, the menus and the bindings; the
//! edit fields at every width; prints of every byte, colour and length;
//! bind, unbind, unbindall, bindlist, condump and the rest with good and bad
//! arguments; the key API; q3history written, read, cut short and broken;
//! the console scrolled, faded and drawn at every screen size), and after
//! every operation the keys and their bindings, the fields, the history,
//! the console's text, the save buffer, cl, clc and cls byte for byte, the
//! cvars, the files written, every engine call, draw and print and what it
//! was handed, the errors, what came back and every block allocated must be
//! the same.
//!
//! KEYS_FUZZ=n runs n scenarios (200) of KEYS_OPS operations (600).  To
//! chase a failure: KEYS_FIRST=k starts at scenario k, KEYS_VERBOSE=1 names
//! each scenario, 2 each operation and every call.
const std = @import("std");
const cast = @import("cast").cast;
const keys = @import("keys.zig");
const console = @import("console.zig");

export fn zig_keys_save_buffer() [*]u8 {
    return &keys.consoleSaveBuffer;
}
export fn zig_keys_save_size() *c_int {
    return &keys.consoleSaveBufferSize;
}
export fn zig_con() [*]u8 {
    return @ptrCast(&console.con);
}
export fn zig_con_size() c_int {
    return @sizeOf(console.Console);
}

extern fn keys_run(seed: u32, nops: c_int, verbose: c_int, why: [*]u8, whylen: c_int) c_int;
extern fn keys_unmarked() ?[*:0]const u8;
extern var keys_stats: [16]c_int;

fn envInt(name: [*:0]const u8, default: usize) usize {
    const s = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(s), 10) catch default;
}

test "cl_keys, cl_console: Zig and C type, bind, print and draw the same" {
    const runs = envInt("KEYS_FUZZ", 200);
    const nops = envInt("KEYS_OPS", 600);
    const first = envInt("KEYS_FIRST", 0);
    const verbose = envInt("KEYS_VERBOSE", 0);
    var why: [512]u8 = @splat(0);
    for (first..runs) |run| {
        const seed: u32 = cast(u32, run * 7919 + 1);
        if (0 < verbose) std.debug.print("scenario {d} seed {d}\n", .{ run, seed });
        const r = keys_run(seed, cast(c_int, nops), cast(c_int, verbose), &why, why.len);
        if (r != 0) {
            std.debug.print("scenario {d}, operation {d}: {s}\n", .{ run, r - 1, std.mem.sliceTo(&why, 0) });
            return error.Differs;
        }
    }
    const s = keys_stats;
    std.debug.print("cl_keys, cl_console: {d} scenarios, {d} operations the same ({d} errors; {d} key events, {d} chars, {d} prints, {d} commands, {d} history, {d} draws)\n", .{ runs - first, s[0], s[1], s[3], s[4], s[5], s[6], s[8], s[10] });
    if (first == 0 and 50 <= runs) {
        if (keys_unmarked()) |path| {
            std.debug.print("no scenario took the path with \"{s}\"\n", .{path});
            return error.Uncovered;
        }
    }
}
