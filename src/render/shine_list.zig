//! r_shine: the textures of the game's maps that shine, picked by eye.  Neither
//! their names nor the labels that the maps give them (for the sounds of steps)
//! say it: "steel" can be a rusty roof, "tile" a path of stone.  Those that a
//! map gives a painted reflection already aren't here, nor what can be seen
//! through, which isn't in the picture of depths that reflections come from.
//! Sheet metal isn't either: blurred as it would be, nobody sees a difference.
//! Nor is Eagle's water, which would show the arch of its bridge as a box.
const std = @import("std");

const Shine = [2]f32;
/// How strongly each reflects, and how blurred
const floor: Shine = .{ 0.6, 0.12 };
const glass: Shine = .{ 0.8, 0.03 };

/// (the maps write some with capitals)
const list = std.StaticStringMapWithEql(Shine, std.ascii.eqlIgnoreCase).initComptime(.{
    .{ "textures/urban_will2/will_marble_highres", floor },
    .{ "textures/algiers/algeriaimg", floor },
    .{ "textures/null_twist/cg_tiles_blue_38", floor },
    .{ "textures/sweetnutz/sn_tilefloor3", floor },
    .{ "textures/jeffj/beigetilepattern", floor },
    .{ "textures/ut4_firingrange/flooring", floor },
    .{ "textures/null_beach/sn_tilefloor3", floor },
    .{ "textures/ut4_mykonos/mk_pool04", floor },
    .{ "textures/ut4_mykonos/mk_pool02", floor },
    .{ "textures/jeffj/creamtilepattern", floor },
    .{ "textures/ut4_suburbs/tile_4", floor },
    .{ "textures/ut4_suburbs/tile_1", floor },
    .{ "textures/ut4_suburbs/tile_11", floor },
    .{ "textures/ut4_suburbs/marble_tile", floor },
    .{ "textures/jeffj/juparanabahiacambrian", floor },
    .{ "textures/egypt/juparanavyara", floor },
    .{ "textures/egypt/ivorybrown", floor },
    .{ "textures/walls/rosaferula", floor },
    .{ "textures/ut_turnpike/golgotha_wount", floor },
    .{ "textures/ut_turnpike2/golgotha_wount", floor },
    .{ "textures/ut4_suburbs/wood_vert", floor },
    .{ "textures/bbq/tilefloor2", floor },
    .{ "textures/ut4_firingrange/mainwood", floor },
    .{ "textures/tub/abbeywindow", glass },
    .{ "textures/shaderlab/ind-windows-1", glass },
    .{ "textures/riches_windows/r_factorywin1", glass },
    .{ "textures/runy5/windowking04", glass },
    .{ "textures/pr4/window001_224x352", glass },
    .{ "textures/cow7/wcow_window1", glass },
    .{ "textures/ut4_suburbs/window_ch", glass },
    .{ "textures/ut4_suburbs/arch4", glass },
    .{ "textures/runy5/fenetrekong01", glass },
});

/// Of the shader with this name; 0 if it doesn't shine
pub fn of(name: []const u8) Shine {
    return list.get(name) orelse .{ 0, 0 };
}
