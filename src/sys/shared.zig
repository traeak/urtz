//! What unix.zig and windows.zig have in common: lists of files, and the paths
//! the engine is told when it starts.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("server_c");

extern "c" fn rintf(x: f32) f32;

pub const Path = [c.MAX_OSPATH]u8;

/// Sys_SnapVector
export fn Sys_SnapVector(v: *[3]f32) void {
    for (v) |*x| x.* = rintf(x.*);
}

// ---- lists of files ------------------------------------------------------------

const max_found = 0x1000;

pub const Found = struct {
    names: [max_found][*c]u8,
    count: usize,

    pub fn full(found: *const Found) bool {
        return max_found - 1 <= found.count;
    }

    pub fn add(found: *Found, name: [*:0]const u8) void {
        found.names[found.count] = c.CopyString(name);
        found.count += 1;
    }

    /// Them all in memory of their own, ended by a null, or null if none
    pub fn list(found: *const Found, count: *c_int) [*c][*c]u8 {
        count.* = cast(c_int, found.count);
        if (found.count == 0) return null;
        const copy: [*][*c]u8 = @ptrCast(@alignCast(c.Z_Malloc(cast(c_int, (found.count + 1) * @sizeOf([*c]u8)))));
        @memcpy(copy[0..found.count], found.names[0..found.count]);
        copy[found.count] = null;
        return copy;
    }
};

/// Sys_FreeFileList
export fn Sys_FreeFileList(list: [*c][*c]u8) void {
    if (list == null) return;
    var i: usize = 0;
    while (list[i] != null) : (i += 1) c.Z_Free(list[i]);
    c.Z_Free(@ptrCast(list));
}

// ---- where the files are ------------------------------------------------------------

var cd_path: Path = @splat(0);
var install_path: Path = @splat(0);
pub var home_path: Path = @splat(0);

/// Sys_SetDefaultCDPath: the directory the binary is in
export fn Sys_SetDefaultCDPath(path: [*:0]const u8) void {
    c.Q_strncpyz(&cd_path, path, cd_path.len);
}

/// Sys_DefaultCDPath
export fn Sys_DefaultCDPath() [*c]u8 {
    return &cd_path;
}

/// Sys_SetDefaultInstallPath
export fn Sys_SetDefaultInstallPath(path: [*:0]const u8) void {
    c.Q_strncpyz(&install_path, path, install_path.len);
}

/// Sys_DefaultInstallPath: fs_basepath, unless it is set
export fn Sys_DefaultInstallPath() [*c]u8 {
    return if (install_path[0] != 0) &install_path else c.Sys_Cwd();
}

/// Sys_SetDefaultHomePath
export fn Sys_SetDefaultHomePath(path: [*:0]const u8) void {
    c.Q_strncpyz(&home_path, path, home_path.len);
}
