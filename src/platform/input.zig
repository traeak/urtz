//! SDL3 keyboard / mouse / joystick: replaces the IN_* half of
//! code/unix/sdl_glimp.c.
//!
//! What changed versus the SDL 1.2 code:
//!   * mouse look uses SDL relative mode: raw, unaccelerated deltas, with
//!     sub-pixel remainders carried between events instead of dropped;
//!   * typed text arrives as UTF-8 text events (SDL3 dropped keysym.unicode),
//!     and console control characters (backspace, enter, ctrl+letter, ...) are
//!     synthesised from key events, as SDL 1.2 used to deliver them;
//!   * the console key is bound by physical position (the key below Esc), so
//!     it works on non-US layouts;
//!   * the mouse wheel is its own event and is turned into press+release.
const std = @import("std");
const cast = @import("cast").cast;
const c = @import("c");
const eng = @import("engine.zig");
const video = @import("video.zig");
const gpu = @import("../render/gpu.zig");

/// unix_shared.c reads this for sub-frame event timing.
export var in_subframe: ?*eng.Cvar = null;

var in_mouse: ?*eng.Cvar = null;
var in_nograb: ?*eng.Cvar = null;
var in_joystick: ?*eng.Cvar = null;
var in_joystick_debug: ?*eng.Cvar = null;
var joy_threshold: ?*eng.Cvar = null;
var in_joystick_no: ?*eng.Cvar = null;

var mouse_avail = false;
var mouse_active = false;
var rel_x: f32 = 0;
var rel_y: f32 = 0;
var wheel_acc: f32 = 0;

pub fn noGrab() bool {
    return in_nograb != null and eng.cvarInt(in_nograb) != 0;
}

fn k(key: anytype) c_int {
    return cast(c_int, key);
}

fn setRelative(on: bool) void {
    const w = video.window orelse return;
    _ = c.SDL_SetWindowRelativeMouseMode(w, on);
}

pub fn releaseMouse() void {
    if (mouse_active and !noGrab()) setRelative(false);
}

pub export fn IN_Init() void {
    eng.dprint("\n------- Input Initialization -------\n", .{});
    in_mouse = eng.Cvar_Get("in_mouse", "1", eng.CVAR_ARCHIVE);
    in_subframe = eng.Cvar_Get("in_subframe", "1", eng.CVAR_ARCHIVE);
    in_nograb = eng.Cvar_Get("in_nograb", "0", 0);
    in_joystick = eng.Cvar_Get("in_joystick", "0", eng.CVAR_ARCHIVE | eng.CVAR_LATCH);
    in_joystick_debug = eng.Cvar_Get("in_debugjoystick", "0", eng.CVAR_TEMP);
    joy_threshold = eng.Cvar_Get("joy_threshold", "0.15", eng.CVAR_ARCHIVE);
    // Same scale as the SDL 1.2 build so existing sensitivity settings carry over.
    eng.Cvar_Set("cl_platformSensitivity", "2.0");

    mouse_avail = eng.cvarFloat(in_mouse) != 0;
    rel_x = 0;
    rel_y = 0;
    wheel_acc = 0;
    IN_StartupJoystick();
    eng.dprint("------------------------------------\n", .{});
}

pub export fn IN_Shutdown() void {
    IN_DeactivateMouse();
    mouse_avail = false;
    closeJoystick();
    if (c.SDL_WasInit(c.SDL_INIT_JOYSTICK) != 0) c.SDL_QuitSubSystem(c.SDL_INIT_JOYSTICK);
}

export fn IN_ActivateMouse() void {
    if (!mouse_avail or video.window == null) return;
    if (!mouse_active) {
        if (!noGrab()) setRelative(true);
        rel_x = 0;
        rel_y = 0;
        mouse_active = true;
    }
}

export fn IN_DeactivateMouse() void {
    if (!mouse_avail or video.window == null) return;
    if (mouse_active) {
        if (!noGrab()) setRelative(false);
        mouse_active = false;
    }
}

export fn IN_Frame() void {
    IN_JoyMove();
    // In a window with the console down, give the pointer back to the desktop.
    if (eng.Glue_ConsoleActive() != 0 and eng.cvarInt(eng.r_fullscreen) == 0) {
        IN_DeactivateMouse();
        return;
    }
    IN_ActivateMouse();
}

export fn IN_Activate() void {}
export fn KBD_Init() void {}
export fn KBD_Close() void {}

export fn Sys_SendKeyEvents() void {
    if (video.window == null) return;
    gpu.presentIfDone();
    handleEvents();
}

// ---- keyboard ------------------------------------------------------------------

fn translateKey(sym: c.SDL_Keycode, scancode: c.SDL_Scancode) c_int {
    // Console key by physical position, independent of keyboard layout.
    if (scancode == c.SDL_SCANCODE_GRAVE) return '`';
    if (' ' <= sym and sym <= '~') return cast(c_int, sym);

    return switch (sym) {
        c.SDLK_PAGEUP => k(c.K_PGUP),
        c.SDLK_KP_9 => k(c.K_KP_PGUP),
        c.SDLK_PAGEDOWN => k(c.K_PGDN),
        c.SDLK_KP_3 => k(c.K_KP_PGDN),
        c.SDLK_KP_7 => k(c.K_KP_HOME),
        c.SDLK_HOME => k(c.K_HOME),
        c.SDLK_KP_1 => k(c.K_KP_END),
        c.SDLK_END => k(c.K_END),
        c.SDLK_KP_4 => k(c.K_KP_LEFTARROW),
        c.SDLK_LEFT => k(c.K_LEFTARROW),
        c.SDLK_KP_6 => k(c.K_KP_RIGHTARROW),
        c.SDLK_RIGHT => k(c.K_RIGHTARROW),
        c.SDLK_KP_2 => k(c.K_KP_DOWNARROW),
        c.SDLK_DOWN => k(c.K_DOWNARROW),
        c.SDLK_KP_8 => k(c.K_KP_UPARROW),
        c.SDLK_UP => k(c.K_UPARROW),
        c.SDLK_ESCAPE => k(c.K_ESCAPE),
        c.SDLK_KP_ENTER => k(c.K_KP_ENTER),
        c.SDLK_RETURN => k(c.K_ENTER),
        c.SDLK_TAB => k(c.K_TAB),
        c.SDLK_F1 => k(c.K_F1),
        c.SDLK_F2 => k(c.K_F2),
        c.SDLK_F3 => k(c.K_F3),
        c.SDLK_F4 => k(c.K_F4),
        c.SDLK_F5 => k(c.K_F5),
        c.SDLK_F6 => k(c.K_F6),
        c.SDLK_F7 => k(c.K_F7),
        c.SDLK_F8 => k(c.K_F8),
        c.SDLK_F9 => k(c.K_F9),
        c.SDLK_F10 => k(c.K_F10),
        c.SDLK_F11 => k(c.K_F11),
        c.SDLK_F12 => k(c.K_F12),
        c.SDLK_F13 => k(c.K_F13),
        c.SDLK_F14 => k(c.K_F14),
        c.SDLK_F15 => k(c.K_F15),
        c.SDLK_BACKSPACE => k(c.K_BACKSPACE),
        c.SDLK_KP_PERIOD => k(c.K_KP_DEL),
        c.SDLK_DELETE => k(c.K_DEL),
        c.SDLK_PAUSE => k(c.K_PAUSE),
        c.SDLK_LSHIFT, c.SDLK_RSHIFT => k(c.K_SHIFT),
        c.SDLK_LCTRL, c.SDLK_RCTRL => k(c.K_CTRL),
        c.SDLK_LALT, c.SDLK_RALT => k(c.K_ALT),
        c.SDLK_LGUI, c.SDLK_RGUI => k(c.K_SUPER),
        c.SDLK_KP_5 => k(c.K_KP_5),
        c.SDLK_INSERT => k(c.K_INS),
        c.SDLK_KP_0 => k(c.K_KP_INS),
        c.SDLK_KP_MULTIPLY => k(c.K_KP_STAR),
        c.SDLK_KP_PLUS => k(c.K_KP_PLUS),
        c.SDLK_KP_MINUS => k(c.K_KP_MINUS),
        c.SDLK_KP_DIVIDE => k(c.K_KP_SLASH),
        c.SDLK_KP_EQUALS => k(c.K_KP_EQUALS),
        c.SDLK_MODE => k(c.K_MODE),
        c.SDLK_APPLICATION => k(c.K_COMPOSE),
        c.SDLK_HELP => k(c.K_HELP),
        c.SDLK_PRINTSCREEN => k(c.K_PRINT),
        c.SDLK_SYSREQ => k(c.K_SYSREQ),
        c.SDLK_MENU => k(c.K_MENU),
        c.SDLK_POWER => k(c.K_POWER),
        c.SDLK_UNDO => k(c.K_UNDO),
        c.SDLK_SCROLLLOCK => k(c.K_SCROLLOCK),
        c.SDLK_NUMLOCKCLEAR => k(c.K_KP_NUMLOCK),
        c.SDLK_CAPSLOCK => k(c.K_CAPSLOCK),
        // Latin-1 "world" keys keep their legacy K_WORLD_n numbering.
        160...255 => k(c.K_WORLD_0) + cast(c_int, sym - 160),
        else => 0,
    };
}

/// Control characters SDL 1.2 delivered as keysym.unicode and the console
/// relies on (line editing, paste, history). SDL3 text events never carry them.
fn controlChar(sym: c.SDL_Keycode, mod: c.SDL_Keymod) c_int {
    return switch (sym) {
        c.SDLK_BACKSPACE => 'h' - 'a' + 1, // ctrl-h
        c.SDLK_RETURN, c.SDLK_KP_ENTER => '\r',
        c.SDLK_TAB => '\t',
        c.SDLK_ESCAPE => 0x1b,
        'a'...'z' => if (mod & c.SDL_KMOD_CTRL != 0) cast(c_int, sym - 'a' + 1) else 0,
        else => 0,
    };
}

fn queueText(text: [*:0]const u8) void {
    const s = std.mem.span(text);
    var it = (std.unicode.Utf8View.init(s) catch return).iterator();
    while (it.nextCodepoint()) |cp| {
        // The console font and protocol are ASCII.
        if (' ' <= cp and cp < 0x7f) eng.Glue_QueChar(cast(c_int, cp));
    }
}

// ---- event pump ----------------------------------------------------------------

fn mouseButtonKey(button: u8) c_int {
    return switch (button) {
        c.SDL_BUTTON_LEFT => k(c.K_MOUSE1),
        c.SDL_BUTTON_MIDDLE => k(c.K_MOUSE3),
        c.SDL_BUTTON_RIGHT => k(c.K_MOUSE2),
        c.SDL_BUTTON_X1 => k(c.K_MOUSE4),
        c.SDL_BUTTON_X2 => k(c.K_MOUSE5),
        else => k(c.K_AUX1) + cast(c_int, (button -% 6) % 16),
    };
}

fn wheel(dy: f32) void {
    if ((0 < dy) != (0 < wheel_acc)) wheel_acc = 0; // direction change
    wheel_acc += dy;
    while (1 <= wheel_acc) : (wheel_acc -= 1) {
        eng.Glue_QueKey(k(c.K_MWHEELUP), 1);
        eng.Glue_QueKey(k(c.K_MWHEELUP), 0);
    }
    while (wheel_acc <= -1) : (wheel_acc += 1) {
        eng.Glue_QueKey(k(c.K_MWHEELDOWN), 1);
        eng.Glue_QueKey(k(c.K_MWHEELDOWN), 0);
    }
}

fn handleEvents() void {
    var e: c.SDL_Event = undefined;
    while (c.SDL_PollEvent(&e)) {
        const t: u32 = e.type;
        switch (t) {
            c.SDL_EVENT_KEY_DOWN => {
                // Key repeat only while a menu/console/chat field has focus.
                if (e.key.repeat and eng.Glue_KeyCatchers() == 0) continue;
                const key = translateKey(e.key.key, e.key.scancode);
                if (key != 0) eng.Glue_QueKey(key, 1);
                const ch = controlChar(e.key.key, e.key.mod);
                if (ch != 0) eng.Glue_QueChar(ch);
            },
            c.SDL_EVENT_KEY_UP => {
                const key = translateKey(e.key.key, e.key.scancode);
                if (key != 0) eng.Glue_QueKey(key, 0);
            },
            c.SDL_EVENT_TEXT_INPUT => queueText(e.text.text),
            c.SDL_EVENT_MOUSE_MOTION => if (mouse_active) {
                rel_x += e.motion.xrel;
                rel_y += e.motion.yrel;
                const dx: c_int = cast(c_int, @trunc(rel_x));
                const dy: c_int = cast(c_int, @trunc(rel_y));
                rel_x -= cast(f32, dx);
                rel_y -= cast(f32, dy);
                if (dx != 0 or dy != 0) eng.Glue_QueMouse(dx, dy);
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP => {
                eng.Glue_QueKey(mouseButtonKey(e.button.button), @intFromBool(e.button.down));
            },
            c.SDL_EVENT_MOUSE_WHEEL => {
                var dy = e.wheel.y;
                if (e.wheel.direction == c.SDL_MOUSEWHEEL_FLIPPED) dy = -dy;
                wheel(dy);
            },
            c.SDL_EVENT_WINDOW_FOCUS_GAINED => if (mouse_active and !noGrab()) setRelative(true),
            c.SDL_EVENT_QUIT => eng.Sys_Quit(),
            else => {},
        }
    }
}

// ---- joystick --------------------------------------------------------------------
// Ported from the SDL 1.2 code: axes and hats become key presses.

const joy_keys = [16]c_int{
    k(c.K_LEFTARROW), k(c.K_RIGHTARROW), k(c.K_UPARROW), k(c.K_DOWNARROW),
    k(c.K_JOY16),     k(c.K_JOY17),      k(c.K_JOY18),   k(c.K_JOY19),
    k(c.K_JOY20),     k(c.K_JOY21),      k(c.K_JOY22),   k(c.K_JOY23),
    k(c.K_JOY24),     k(c.K_JOY25),      k(c.K_JOY26),   k(c.K_JOY27),
};

// The 4 highest buttons are used for the first hat, and so on downwards.
const hat_keys = [16]c_int{
    k(c.K_JOY29), k(c.K_JOY30), k(c.K_JOY31), k(c.K_JOY32),
    k(c.K_JOY25), k(c.K_JOY26), k(c.K_JOY27), k(c.K_JOY28),
    k(c.K_JOY21), k(c.K_JOY22), k(c.K_JOY23), k(c.K_JOY24),
    k(c.K_JOY17), k(c.K_JOY18), k(c.K_JOY19), k(c.K_JOY20),
};

var stick: ?*c.SDL_Joystick = null;
var stick_buttons: [16]bool = @splat(false);
var stick_old_axes: u32 = 0;
var stick_old_hats = [4]u8{ 0, 0, 0, 0 };

fn closeJoystick() void {
    if (stick) |s| c.SDL_CloseJoystick(s);
    stick = null;
}

pub export fn IN_StartupJoystick() void {
    closeJoystick();
    stick_buttons = @splat(false);
    stick_old_axes = 0;
    stick_old_hats = .{ 0, 0, 0, 0 };

    if (eng.cvarInt(in_joystick) == 0) {
        eng.dprint("Joystick is not active.\n", .{});
        return;
    }
    if (c.SDL_WasInit(c.SDL_INIT_JOYSTICK) == 0) {
        eng.dprint("Calling SDL_InitSubSystem(SDL_INIT_JOYSTICK)...\n", .{});
        if (!c.SDL_InitSubSystem(c.SDL_INIT_JOYSTICK)) {
            eng.dprint("SDL_InitSubSystem(SDL_INIT_JOYSTICK) failed: {s}\n", .{c.SDL_GetError()});
            return;
        }
    }

    var total: c_int = 0;
    const ids = c.SDL_GetJoysticks(&total) orelse {
        eng.dprint("No joysticks: {s}\n", .{c.SDL_GetError()});
        return;
    };
    defer c.SDL_free(ids);
    eng.dprint("{d} possible joysticks\n", .{total});
    var i: usize = 0;
    while (i < total) : (i += 1)
        eng.dprint("[{d}] {s}\n", .{ i, eng.cstr(c.SDL_GetJoystickNameForID(ids[i]), "?") });

    in_joystick_no = eng.Cvar_Get("in_joystickNo", "0", eng.CVAR_ARCHIVE);
    var n = eng.cvarInt(in_joystick_no);
    if (n < 0 or total <= n) {
        eng.Cvar_Set("in_joystickNo", "0");
        n = 0;
    }
    if (total == 0) {
        eng.dprint("No joystick opened.\n", .{});
        return;
    }
    const s = c.SDL_OpenJoystick(ids[cast(usize, n)]) orelse {
        eng.dprint("No joystick opened.\n", .{});
        return;
    };
    stick = s;
    eng.dprint("Joystick {d} opened\nName:    {s}\nAxes:    {d}\nHats:    {d}\nButtons: {d}\nBalls:   {d}\n", .{
        n,                              eng.cstr(c.SDL_GetJoystickName(s), "?"),
        c.SDL_GetNumJoystickAxes(s),    c.SDL_GetNumJoystickHats(s),
        c.SDL_GetNumJoystickButtons(s), c.SDL_GetNumJoystickBalls(s),
    });
}

fn hatKeys(hat: u8, base: usize, down: c_int) void {
    if (hat & c.SDL_HAT_UP != 0) eng.Glue_QueKey(hat_keys[base + 0], down);
    if (hat & c.SDL_HAT_RIGHT != 0) eng.Glue_QueKey(hat_keys[base + 1], down);
    if (hat & c.SDL_HAT_DOWN != 0) eng.Glue_QueKey(hat_keys[base + 2], down);
    if (hat & c.SDL_HAT_LEFT != 0) eng.Glue_QueKey(hat_keys[base + 3], down);
}

pub export fn IN_JoyMove() void {
    const s = stick orelse return;
    c.SDL_UpdateJoysticks();

    // Trackballs behave like the mouse.
    const nballs = c.SDL_GetNumJoystickBalls(s);
    if (0 < nballs) {
        var bdx: c_int = 0;
        var bdy: c_int = 0;
        var i: c_int = 0;
        while (i < nballs) : (i += 1) {
            var dx: c_int = 0;
            var dy: c_int = 0;
            _ = c.SDL_GetJoystickBall(s, i, &dx, &dy);
            bdx += dx;
            bdy += dy;
        }
        if (bdx != 0 or bdy != 0) {
            if (1 < @abs(bdx)) bdx *= 2;
            if (1 < @abs(bdy)) bdy *= 2;
            eng.Glue_QueMouse(bdx, bdy);
        }
    }

    const nbuttons: usize = cast(usize, @min(@max(c.SDL_GetNumJoystickButtons(s), 0), stick_buttons.len));
    for (0..nbuttons) |i| {
        const pressed = c.SDL_GetJoystickButton(s, cast(c_int, i));
        if (pressed != stick_buttons[i]) {
            eng.Glue_QueKey(k(c.K_JOY1) + cast(c_int, i), @intFromBool(pressed));
            stick_buttons[i] = pressed;
        }
    }

    var hats = [4]u8{ 0, 0, 0, 0 };
    const nhats: usize = cast(usize, @min(@max(c.SDL_GetNumJoystickHats(s), 0), 4));
    for (0..nhats) |i| hats[i] = c.SDL_GetJoystickHat(s, cast(c_int, i));
    for (0..4) |i| {
        if (hats[i] != stick_old_hats[i]) {
            hatKeys(stick_old_hats[i], 4 * i, 0);
            hatKeys(hats[i], 4 * i, 1);
        }
    }
    stick_old_hats = hats;

    var axes: u32 = 0;
    const naxes: usize = cast(usize, @min(@max(c.SDL_GetNumJoystickAxes(s), 0), 16));
    const threshold = eng.cvarFloat(joy_threshold);
    for (0..naxes) |i| {
        const f = cast(f32, c.SDL_GetJoystickAxis(s, cast(c_int, i))) / 32767.0;
        const shift: u5 = @intCast(i * 2);
        if (f < -threshold) {
            axes |= @as(u32, 1) << shift;
        } else if (threshold < f) {
            axes |= @as(u32, 1) << (shift + 1);
        }
    }
    if (axes != stick_old_axes) {
        for (0..16) |i| {
            const bit = @as(u32, 1) << @intCast(i);
            if (axes & bit != 0 and stick_old_axes & bit == 0) eng.Glue_QueKey(joy_keys[i], 1);
            if (axes & bit == 0 and stick_old_axes & bit != 0) eng.Glue_QueKey(joy_keys[i], 0);
        }
    }
    stick_old_axes = axes;
}
