//! Pictures of the screen: screenshots (TGA and JPEG), the small ones of maps
//! for the menus (levelshots), and the frames of a video.  Replaces that part
//! of code/renderer/tr_init.c, which stays in the tree as the reference of
//! init_test.zig (test/r_init_ref.c).
//!
//! The same files as the C, with these faults fixed there too:
//!  - With a width that isn't a multiple of four the TGA pictures were skewed
//!    and the pixels ran over the end of their memory: ReadPixels pads rows of
//!    three bytes a pixel.  It's always asked for four now.
//!  - The rows of a video without compression weren't padded, as the format
//!    wants it.
//!  - Several screenshots in one frame all had the name of the last.
//!  - `screenshot levelshot` without a map was a crash.
//!  - shot9999.tga was never written, though shot9999.jpg was.
//!  - "Wrote" was printed for a screenshot the frame had no room for.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("renderer_c");

const tga_header = 18;
const jpeg_quality = 90;

fn at(n: anytype) usize {
    return cast(usize, n);
}

/// An uncompressed TGA picture of 24 bits
fn tgaHeader(width: c_int, height: c_int) [tga_header]u8 {
    var h: [tga_header]u8 = @splat(0);
    h[2] = 2;
    std.mem.writeInt(u16, h[12..14], @truncate(at(width)), .little);
    std.mem.writeInt(u16, h[14..16], @truncate(at(height)), .little);
    h[16] = 24;
    return h;
}

/// The screen as RGBA, from the bottom up, with the gamma that the display
/// would have added
fn readPixels(x: c_int, y: c_int, width: c_int, height: c_int, to: [*]u8) void {
    c.rhi.ReadPixels.?(x, y, width, height, 4, to);
    if (c.glConfig.deviceSupportsGamma != 0) c.R_GammaCorrect(to, width * height * 4);
}

/// A row of RGBA as BGR; `to` may be the same memory or before it
fn packRow(to: [*]u8, from: [*]const u8, width: usize) void {
    for (0..width) |i| {
        const r, const g, const b = from[i * 4 ..][0..3].*;
        to[i * 3 ..][0..3].* = .{ b, g, r };
    }
}

fn tempMemory(size: usize) [*]u8 {
    return @ptrCast(c.ri.Hunk_AllocateTempMemory.?(cast(c_int, size)).?);
}

// ---- the back end's side ---------------------------------------------------

pub export fn RB_TakeScreenshotCmd(data: *const anyopaque) *const anyopaque {
    const cmd: *align(1) const c.screenshotCommand_t = @ptrCast(data);
    var name = cmd.fileName;
    const pixels = at(cmd.width) * at(cmd.height);
    const buffer = tempMemory(tga_header + pixels * 4);
    defer c.ri.Hunk_FreeTempMemory.?(buffer);

    if (cmd.jpeg != 0) {
        readPixels(cmd.x, cmd.y, cmd.width, cmd.height, buffer);
        c.ri.FS_WriteFile.?(&name, buffer, 1); // makes the directory
        c.SaveJPG(&name, jpeg_quality, cmd.width, cmd.height, buffer);
    } else {
        const picture = buffer + tga_header;
        buffer[0..tga_header].* = tgaHeader(cmd.width, cmd.height);
        readPixels(cmd.x, cmd.y, cmd.width, cmd.height, picture);
        packRow(picture, picture, pixels);
        c.ri.FS_WriteFile.?(&name, buffer, cast(c_int, tga_header + pixels * 3));
    }
    return @as([*]const u8, @ptrCast(data)) + @sizeOf(c.screenshotCommand_t);
}

pub export fn RB_TakeVideoFrameCmd(data: *const anyopaque) *const anyopaque {
    const cmd: *align(1) const c.videoFrameCommand_t = @ptrCast(data);
    readPixels(0, 0, cmd.width, cmd.height, cmd.captureBuffer);

    const size = if (cmd.motionJpeg != 0)
        c.SaveJPGToBuffer(cmd.encodeBuffer, jpeg_quality, cmd.width, cmd.height, cmd.captureBuffer)
    else size: {
        const width = at(cmd.width);
        const row = std.mem.alignForward(usize, width * 3, 4);
        for (0..at(cmd.height)) |y| {
            const to = cmd.encodeBuffer + y * row;
            packRow(to, cmd.captureBuffer + y * width * 4, width);
            @memset(to[width * 3 .. row], 0);
        }
        break :size cast(c_int, row * at(cmd.height));
    };
    c.ri.CL_WriteAVIVideoFrame.?(cmd.encodeBuffer, size);
    return @as([*]const u8, @ptrCast(data)) + @sizeOf(c.videoFrameCommand_t);
}

// ---- the console's commands ------------------------------------------------

const Name = [c.MAX_SCREENSHOT_NAME]u8;

/// levelshots/<map>.tga, 128 x 128: each pixel the average of 12, out of the
/// 512 x 384 that the screen is taken for
fn levelShot() void {
    const printf = c.ri.Printf.?;
    if (c.tr.world == null) {
        printf(c.PRINT_ALL, "ScreenShot: no map for a levelshot\n");
        return;
    }
    var name: Name = undefined;
    c.Com_sprintf(&name, name.len, "levelshots/%s.tga", &c.tr.world.*.baseName);

    const side = 128;
    const size = tga_header + side * side * 3;
    const width = at(c.glConfig.vidWidth);
    const height = at(c.glConfig.vidHeight);
    const source = tempMemory(width * height * 4);
    defer c.ri.Hunk_FreeTempMemory.?(source);
    const buffer = tempMemory(size);
    defer c.ri.Hunk_FreeTempMemory.?(buffer);

    buffer[0..tga_header].* = tgaHeader(side, side);
    c.rhi.ReadPixels.?(0, 0, c.glConfig.vidWidth, c.glConfig.vidHeight, 4, source);

    const x_scale = cast(f32, width) / 512.0;
    const y_scale = cast(f32, height) / 384.0;
    for (0..side) |y| for (0..side) |x| {
        var sum: @Vector(3, u32) = @splat(0);
        for (0..3) |yy| for (0..4) |xx| {
            const row = cast(usize, cast(f32, y * 3 + yy) * y_scale);
            const column = cast(usize, cast(f32, x * 4 + xx) * x_scale);
            const r, const g, const b = source[4 * (width * row + column) ..][0..3].*;
            sum += .{ b, g, r };
        };
        const average: @Vector(3, u8) = @intCast(sum / @as(@Vector(3, u32), @splat(12)));
        buffer[tga_header + 3 * (y * side + x) ..][0..3].* = average;
    };
    if (c.glConfig.deviceSupportsGamma != 0) c.R_GammaCorrect(buffer + tga_header, side * side * 3);

    c.ri.FS_WriteFile.?(&name, buffer, size);
    printf(c.PRINT_ALL, "Wrote %s\n", &name);
}

fn queue(name: *const Name, jpeg: bool) bool {
    const cmd: *align(1) c.screenshotCommand_t = @ptrCast(c.R_GetCommandBuffer(@sizeOf(c.screenshotCommand_t)) orelse {
        c.ri.Printf.?(c.PRINT_ALL, "ScreenShot: too many in one frame\n");
        return false;
    });
    cmd.* = .{
        .commandId = c.RC_SCREENSHOT,
        .width = c.glConfig.vidWidth,
        .height = c.glConfig.vidHeight,
        .fileName = name.*,
        .jpeg = @intFromBool(jpeg),
    };
    return true;
}

/// screenshot [name | silent | levelshot], and screenshotJPEG: under the
/// first free number without a name, and without a message if silent
fn Command(comptime jpeg: bool) type {
    return struct {
        const extension = if (jpeg) "jpg" else "tga";

        /// Goes on from the last one: a video as screenshots can be thousands
        var number: c_int = 0;

        fn run() callconv(.c) void {
            const printf = c.ri.Printf.?;
            const arg = c.ri.Cmd_Argv.?(1);
            const word = std.mem.span(arg);
            if (std.mem.eql(u8, word, "levelshot")) return levelShot();
            const silent = std.mem.eql(u8, word, "silent");

            var name: Name = @splat(0);
            if (c.ri.Cmd_Argc.?() == 2 and !silent) {
                c.Com_sprintf(&name, name.len, "screenshots/%s." ++ extension, arg);
            } else {
                while (number <= 9999) : (number += 1) {
                    c.Com_sprintf(&name, name.len, "screenshots/shot%04i." ++ extension, number);
                    if (c.ri.FS_FileExists.?(&name) == 0) break;
                } else {
                    printf(c.PRINT_ALL, "ScreenShot: Couldn't create a file\n");
                    return;
                }
                number += 1;
            }
            if (!queue(&name, jpeg)) return;
            if (!silent) printf(c.PRINT_ALL, "Wrote %s\n", &name);
        }
    };
}

pub const screenshot = Command(false).run;
pub const screenshotJPEG = Command(true).run;
