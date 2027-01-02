//! Loading a game's .qvm and restarting it (src/vm/vm.zig), with files and a hunk of the test's
//! (test/vm_restart_stubs.c): what is written past an allocation is found there.
const std = @import("std");
const t = @import("types.zig");
const testing = std.testing;

comptime {
    _ = @import("vm.zig");
    _ = @import("interp.zig");
}

extern fn VM_Create(module: ?[*:0]const u8, systemCalls: ?t.SystemCall, interpret: c_int) ?*t.Vm;
extern fn VM_Free(vm: *t.Vm) void;
extern fn test_restart(vm: *t.Vm, err: *?[*:0]const u8) ?*t.Vm;
extern fn test_file(bytes: ?[*]const u8, len: c_int) void;
/// files that were read and not freed, and allocations that were written past
extern fn test_open_files() c_int;
extern fn test_overrun() c_int;

fn syscall(_: [*c]isize) callconv(.c) isize {
    return 0;
}

const Qvm = struct {
    data: []const u8,
    bss: c_int = 0,
    jumps: []const u8 = &.{ 0, 0, 0, 0 },
    /// of the one constant in its code
    constant: u8 = 1,
    magic: c_int = t.VM_MAGIC_VER2,

    /// Its file, in `buf`
    fn write(q: Qvm, buf: *align(4) [8192]u8) []const u8 {
        const code = [_]u8{ 3, 8, 0, 0, 0, 8, q.constant, 0, 0, 0, 4, 8, 0, 0, 0 }; // ENTER 8, CONST, LEAVE 8
        const code_len = 16;
        var h = std.mem.zeroes(t.Header);
        h.vmMagic = q.magic;
        h.instructionCount = 3;
        h.codeOffset = @sizeOf(t.Header);
        h.codeLength = code.len;
        h.dataOffset = h.codeOffset + code_len;
        h.dataLength = @intCast(q.data.len);
        h.bssLength = q.bss;
        h.jtrgLength = @intCast(q.jumps.len);
        @memset(buf, 0);
        @memcpy(buf[0..@sizeOf(t.Header)], std.mem.asBytes(&h));
        @memcpy(buf[@sizeOf(t.Header)..][0..code.len], &code);
        const at = @sizeOf(t.Header) + code_len;
        @memcpy(buf[at..][0..q.data.len], q.data);
        @memcpy(buf[at + q.data.len ..][0..q.jumps.len], q.jumps);
        return buf[0 .. at + q.data.len + q.jumps.len];
    }
};

var buffer: [8192]u8 align(4) = undefined;

fn use(q: Qvm) void {
    const file = q.write(&buffer);
    test_file(file.ptr, @intCast(file.len));
}

const data: [64]u8 = @splat(5);
const changed: [64]u8 = @splat(6);
const game: Qvm = .{ .data = &data, .bss = 100 };

test "a restart sets the data back, in the same memory" {
    use(game);
    const vm = VM_Create("qagame", syscall, 1).?;
    defer VM_Free(vm);
    const base = vm.dataBase.?;
    for (0..3) |_| {
        @memset(base[0..256], 0xee);
        var err: ?[*:0]const u8 = null;
        try testing.expectEqual(vm, test_restart(vm, &err).?);
        try testing.expect(err == null);
        try testing.expectEqual(base, vm.dataBase.?);
        try testing.expectEqualSlices(u8, game.data, base[0..64]);
        try testing.expect(std.mem.allEqual(u8, base[64..256], 0));
    }
    try testing.expectEqual(0, test_open_files());
    try testing.expectEqual(0, test_overrun());
}

test "a restart refuses a file that isn't the one that was loaded" {
    const large: [4000]u8 = @splat(7);
    const others = [_]Qvm{
        .{ .data = &large }, // would be written past the data
        .{ .data = game.data, .bss = 5000 }, // so would the zeroes
        .{ .data = game.data, .bss = game.bss, .jumps = large[0..400] }, // past the jump targets
        // these fit, but the code stays the old one's
        .{ .data = game.data, .bss = game.bss, .constant = 2 },
        .{ .data = &changed, .bss = game.bss },
        .{ .data = game.data[0..32], .bss = game.bss },
        .{ .data = game.data, .bss = game.bss, .magic = 0 },
    };
    for (others) |other| {
        use(game);
        const vm = VM_Create("qagame", syscall, 1).?;
        use(other);
        var err: ?[*:0]const u8 = null;
        const restarted = test_restart(vm, &err);
        try testing.expectEqual(0, test_overrun());
        try testing.expect(restarted == null);
        try testing.expect(std.mem.find(u8, std.mem.span(err.?), "vm/qagame.qvm has changed") != null);
        try testing.expectEqual(0, test_open_files());
        // and it is gone, so that the next map loads the new one
        try testing.expectEqual(0, vm.name[0]);
    }
    use(others[0]);
    const vm = VM_Create("qagame", syscall, 1).?;
    defer VM_Free(vm);
    try testing.expectEqualSlices(u8, &large, vm.dataBase.?[0..large.len]);
    var err: ?[*:0]const u8 = null;
    try testing.expectEqual(vm, test_restart(vm, &err).?);
}

test "a restart without the file" {
    use(game);
    const vm = VM_Create("qagame", syscall, 1).?;
    test_file(null, 0);
    var err: ?[*:0]const u8 = null;
    try testing.expect(test_restart(vm, &err) == null);
    try testing.expectEqualStrings("VM_Restart failed.\n", std.mem.span(err.?));
}
