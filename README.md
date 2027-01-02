ioQuake3 engine for Urban Terror 4.x
====================================

The engine that runs [Urban Terror](http://www.urbanterror.info) 4.3: a game
client and a dedicated server for Linux, macOS and Windows. It is a fork of
Frozen Sand's ioQuake3 engine, being rewritten in Zig, with a new renderer on
Vulkan, Metal and Direct3D 12. It has no game data: maps, weapons and sounds
come with Urban Terror.

* [Getting started](#getting-started): game data, starting, maps, settings
* [Running a server](#running-a-server)
* [Building](#building)
* [Improvements](#addons--improvements) and [settings](#new-cvars)
* [Engine notes](docs/engine-notes.md): how the parts work and how they were tested

## Getting started

### 1. Get the game

Install Urban Terror 4.3 from http://www.urbanterror.info. What the engine
needs is its folder `q3ut4`, with the files `zUrT43_*.pk3`.

### 2. Build the engine

With Zig 0.17, SDL 3.2 or later, libvorbis and libogg (more under
[Building](#building)):

    zig build -Doptimize=fast

The client is then `zig-out/bin/Quake3-UrT.x86_64` (`.arm64` on ARM). On Linux
and Windows a small library lies next to it, `liburt-vulkan.so` or
`urt-vulkan.dll`: keep the two together if you move the client. The game runs
without it too, but slower with anti-aliasing on some graphics cards, and
always on graphics chips without memory of their own
(`r_vulkanHelper`).

### 3. Say where the game is

The engine looks for `q3ut4` in two folders:

| | Game data (`fs_basepath`) | Your own files (`fs_homepath`) |
|---|---|---|
| Linux | `/usr/share/urbanterror` | `~/.q3a` |
| macOS | where the program is | `~/Library/Application Support/Quake3` |
| Windows | where the program is | `%APPDATA%\Quake3` |

If the game is somewhere else, name the folder that *contains* `q3ut4`, not
`q3ut4` itself:

    zig-out/bin/Quake3-UrT.x86_64 +set fs_basepath /games/UrbanTerror43

or build that in: `zig build -Doptimize=fast -Dbasedir=/games/UrbanTerror43`.
`+set fs_homepath /some/folder` does the same for your own files. Both work only
on the command line, not in a config file.

**"Couldn't load default.cfg"** means that the game wasn't found. The lines above
it, after "Current search path", say where the engine looked.

### 4. Add maps

Put a map's `.pk3` file into `q3ut4` in the folder for your own files, on Linux
`~/.q3a/q3ut4/`, and start the game again. Your config (`q3config.cfg`),
screenshots, demos and downloaded maps are there too. If a file is in both
folders, your own is used. The console command `path` lists every folder and
`.pk3` in use.

To try a map alone, start with `+devmap ut4_casa`, or type `devmap ut4_casa` in the
console (the `~` key).

### 5. Settings

Setup > System has the graphics settings. "Graphics" has the screen's mode, the
frame rate and vertical sync. "Quality" and "Effects" have what this
engine adds: how clean the picture is, and what is added to it.

For a slow computer, start with "Preset: Low" at the top of "Quality": it turns
off, on both pages, what costs time, and "My Own" brings back what you had.

| Quality page | Setting | |
|---|---|---|
| Preset | `r_preset` | "Low" for slow computers, "My Own" for your own settings |
| Anti-aliasing | `r_ext_multisample` | smooth edges; 4x is a good start |
| 3D Resolution | `r_supersample` | below 100%: faster on weak graphics cards; above: smooths everything, but expensive |
| Edge Smoothing | `r_edgeAA` | FXAA or SMAA, for slower graphics cards |
| Sharpening | `r_sharpen` | crisper textures and edges |
| Anisotropic Filter | `r_ext_texture_filter_anisotropic` | sharper floors and walls at an angle |
| Distant Textures | `r_simpleMipMaps` | "Smooth" (0) makes textures far away softer and calmer, "Sharp" (1) is the default |
| Curve Detail | `r_curveDetail` | rounder arches, pipes and pillars |
| Contrast | `r_contrast` | darker shadows and brighter lights, or softer ones |
| Colors | `r_saturation` | paler or richer colors |
| Fast Brightness | `r_fastGamma` | faster on weak graphics cards, without anti-aliasing and effects |
| Faster Response | `r_fasterResponse` | Linux with an AMD card: keeps the card's clock up in a match, for about 3 ms less delay and more power; off by default |

| Effects page | Setting | |
|---|---|---|
| Bloom | `r_bloom` | a glow around what is bright |
| Ambient Occlusion | `r_ssao` | softer light in corners |
| Soft Smoke | `r_softSmoke` | no hard line where smoke meets the ground and walls |
| Plant Sway | `r_plantSway` | trees, bushes and grass move in a light wind |
| Player Shadows | `r_playerShadows` | players cast shadows on the map |
| Reflections | `r_shine` | polished floors, marble and windows reflect what is on the screen |
| Dynamic Lights | `r_dlightMode` | muzzle flashes and explosions, for each pixel |
| Sun Shafts | `r_sunShafts` | light that comes past what hides the sun |

Press Apply afterwards: some only change then. [New CVARs](#client-1) has the
details. Settings are kept in `q3config.cfg`; what you put into `autoexec.cfg`
next to it is run at every start.

### Tearing, and FreeSync on Linux

"Vertical Sync" (`r_swapinterval 1`) stops tearing but adds some delay. A monitor
with FreeSync needs no vertical sync, as long as the frame rate stays below the
monitor's. With X11 and an AMD graphics card:

* Turn it on in `/etc/X11/xorg.conf.d/20-freesync.conf`, and start X again:

        Section "OutputClass"
            Identifier "AMDgpu FreeSync"
            MatchDriver "amdgpu"
            Driver "amdgpu"
            Option "VariableRefresh" "true"
        EndSection

* If both of AMD's Vulkan drivers are installed (Mesa's RADV and amdvlk), start the
  game with Mesa's. Without this line, on a computer with both, the game's window
  didn't ask for FreeSync:

        VK_DRIVER_FILES=/usr/share/vulkan/icd.d/radeon_icd.x86_64.json zig-out/bin/Quake3-UrT.x86_64

* Limit the frame rate with `com_maxfps`. The engine counts whole milliseconds a
  frame, so 91 to 100 all give 100 frames a second, and 90 gives 90.9. Until the
  next frame is due the game sleeps, a millisecond at a time. `com_yieldCPU 0` keeps
  a processor core busy instead, as before.

While the game runs, `xprop -name Quake3-UrT _VARIABLE_REFRESH` in a terminal says
`_VARIABLE_REFRESH(CARDINAL) = 1` if it is in use.

## Running a server

    zig build ded -Doptimize=fast
    zig-out/bin/Quake3-UrT-Ded.x86_64 +exec server.cfg +map ut4_casa

It needs the same game data, found the same way, but neither SDL nor a graphics
card. The game comes with `q3ut4/server_example.cfg`: copy it to
`~/.q3a/q3ut4/server.cfg` and change the name, the passwords and the rest. Players
connect to UDP port 27960; `+set net_port` changes it. `+set dedicated 1` keeps the
server off the public list.

## Building

Requires Zig 0.17.x plus SDL 3.2+ and libvorbis/libogg, and to play a
graphics driver with Vulkan (Metal on macOS, Direct3D 12 on Windows). Ogg
Vorbis can be left out with `-Dvorbis=false`. There is no OpenAL backend:
sound is the dmaHD mixer through SDL3.

    zig build                    # client + dedicated server -> zig-out/bin/
    zig build ded                # dedicated server only (no SDL)
    zig build -Doptimize=fast    # optimized build
    zig build test               # Zig-vs-original-C differential tests
    zig build -Dbasedir=/path    # default fs_basepath
    zig build -Dqvm-jit=false    # run QVMs in the interpreter instead of the JIT

Platforms: Linux, macOS and Windows, on x86_64 and arm64. Binaries are
named `Quake3-UrT.<arch>` / `Quake3-UrT-Ded.<arch>` (`x86_64`, `arm64`;
`.exe` on Windows).

* **macOS:** `brew install sdl3 libvorbis`, then
  `zig build -Doptimize=fast`; Homebrew's prefix is found automatically
  (`-Ddeps=PREFIX` to override). It renders with Metal.
  `fs_basepath` defaults to the directory holding the binary (or the
  `.app`), so put it next to `q3ut4/` as UrT's Mac releases do; the home
  path is `~/Library/Application Support/Quake3`. No `.app` bundle or code
  signing yet: run it from a terminal.
* **Linux:** `fs_basepath` defaults to `/usr/share/urbanterror`, the home
  path to `~/.q3a`.
* **Windows:** `zig build -Dtarget=x86_64-windows-gnu -Ddeps=PREFIX`
  (cross-compiled; building on Windows itself is untested), where `PREFIX` holds SDL3's headers in
  `include/` and MinGW import libraries in `lib/` (`SDL3.lib`: a
  copy of SDL's `libSDL3.dll.a` under that name will do; likewise vorbis/ogg, or their static
  `lib*.a`, unless `-Dvorbis=false`); ship
  `SDL3.dll` (and the vorbis/ogg DLLs) next to the exe. The
  dedicated server needs no DLLs. System layer: `src/sys/windows*.zig`
  (the old `win32/` window/input/sound code is not used; SDL3 does that).
  `fs_basepath` defaults to the exe's directory, the home path to
  `%APPDATA%\Quake3` (the old Windows engine kept configs beside the exe;
  `+set use_defaultHomePath 0` restores that). Both are console programs for now.
* **arm64** (Apple Silicon, arm64 Linux, Windows on ARM): QVMs are
  JIT-compiled here too (`src/vm/jit_a64.zig`, see the [engine notes](docs/engine-notes.md)).
* Status: the macOS build runs on an Apple M4 Pro, built there with
  `-Doptimize=fast`: a map loads and plays, and the picture has no visible
  faults with the effects on (Metal); sound and the mouse work. Its speed
  hasn't been measured, nor have downloads been tried. The x86_64 macOS build and the
  Windows builds (x86_64, arm64) compile and link,
  checked by cross-compiling from Linux against stand-in libraries. The
  Windows x86_64 builds have run under Wine (not yet on real Windows): the
  dedicated server (ut4_casa, game QVM interpreted and JIT-compiled,
  console input, default paths) with a Linux client connected and playing, and the client on
  Vulkan, whose screenshots match the Linux client's apart from the HUD
  clock. Not exercised there: sound, mouse grab,
  fullscreen, downloads. Not yet run: the x86_64 macOS
  build, and of the arm64 builds for Linux and Windows any but the static
  Linux dedicated server under qemu (QVM layer).
* Cross-compiling a macOS client needs macOS builds of SDL3/vorbis to
  link against (`-Ddeps`); the dedicated server cross-compiles with no
  extra files.

What is left of the C under `code/` is either still part of the engine or what the tests compare the Zig with.

## Addons & Improvements

### *Server*
    
* Added logging capability: writes in the same log file as the game module
* Added position save/load: fixed permanent position save/load not working in game module
* Added server-side ghosting feature: fix partial entity collision in jump mode
* Added flood protect fix: allow 2 reliable client commands every 1.5 seconds
* Added `tell` command: send a private message to a specific client
* Added RCON `teleport` command: teleport a specific client to another location
* Added RCON `position` command: retrieve client world coordinates
* Added RCON `sendclientcommand` command: send a reliable command as a specific client
* Added RCON `spoof` command: send a game client command as a specific client
* Added RCON `forcecvar` command: force a client USERINFO cvar to a specific value
* Added RCON `follow` command: use QVM follow command but introduces pattern matching
* Allow client position load while being in a jump run (reset running timer if necessary)
* Improved map searching algorithm
* Fixed `stopserverdemo` command being executed on non-dedicated servers
* Replaced auth ban message with something understandable
* Unlocked `sv_fps` cvar from game module constraint
* Use of the new pure list system by default: removes compatibility with Q3A clients
* Enforce Sv_minrate and sv_maxrate
### *Client*

* Correctly draw new game module color codes in console
* Correctly hide clock when `cg_draw2d` is set to zero
* Fixed clipboard data paste crashing the client engine on unix systems
* Fixed linux/macOS copy&paste considering only the first six chars of a string
* Fixed linux SDL gamma bug using XF86
* Improved in-game console
* Improved windows dedicated console readability
* Removed Snaps command so that clients always run at the correct rate for the desired sv_fps no client modifcations nessary 
* Added `cvarsearch` command to lookup cvars by partial names
* The server list falls back to the next master (`cl_master2`, `cl_master3`) when the one asked does not answer within 2 seconds, and takes lists only from the master it asked
* The server list also fills, and servers show their ping and players, while you host a game yourself; before, it stayed empty until the game was started again
* Leaving a game you host yourself ends its server; before, it went on behind the menu and took processor time

## New CVARs

### *Server*

* `sv_callvoteWaitTime` - defines the amount of seconds between callvotes
* `sv_autoDemo` - auto record serverside demos of everyone when in matchmode
* `sv_disableRadio` - totally disable radio calls in jump mode
* `sv_ghostRadius` - specify the radius of the ghosting bounding box
* `sv_hideChatCmd` - hide big brother bot commands to everyone but the who issued them
* `sv_dropSuffix` -  a custom message in the disconnect box when a client gets disconnected
* `sv_dropSignature` - a signature to be attached to the drop suffix message
* `sv_checkClientGuid` - check guid validity upon client connection
* `sv_antiWallhack` - 1 (the default): players behind walls aren't sent to those who can't see or hear them, so that cheats that show players through walls have less to show; 0: off. Players of the same team, and those a spectator watches, are always sent, and so is anyone who is close, about to come into view or making a sound nearby. Only solid walls hide anyone, not glass, fences, doors or curved surfaces; through a crack narrower than 8 units a player may be missing. With 32 players it takes up to about 1% of one processor core (a Ryzen 7 5700X)
* `sv_antiWallhackLead` - how many milliseconds earlier than has to be a player is sent who is about to come into view, on top of the viewer's ping and one server frame: 50 by default, 0 to 500. With bots it made little difference: sounds give away far more. Raise it if players pop up late
* `sv_antiWallhackSounds` - from how far away (in the game's units) players behind walls are sent because of a sound they make: 0 (the default) as far as it can be heard, about 1500 or, for weapons, 3100. Anything lower hides more from cheats, but what is further away can't be heard through walls. Footsteps (Urban Terror 4.3's) always can, and they are most of what gives hidden players away, so it only helps so much: with bots, 1000 cut the time hidden players were sent from 71% to 50% on Austria, but only by 8 to 10 points on Casa, Abbey and Turnpike
* `sv_antiWallhackLog` - 1: the server's console says (and its log file, with `logfile` set; not the game's own log) who kept their aim on a moving enemy behind a wall for a second or more, one they hadn't seen for a second before. 0 (the default): off. It happens by chance too, so it says whom to watch, not who cheats; nobody is told or thrown out. With `sv_antiWallhack 1` it finds less, as a cheat has less to go by. Someone who changes targets within a second isn't found
* `sv_antiWallhackView` - 1: shows what `sv_antiWallhack` does, to whoever hosts a game with cheats (`/devmap <map>`, then `/sv_antiWallhackView 1`), and to nobody else: a box around each living enemy, also through walls. Green: in view (dark green: just seen); light blue: about to appear; white: close by; yellow: sent for its footsteps; orange: sent for another sound; light grey: hidden; dark grey: in another part of the map, which the game never sends. On the left is how many there are of each now and how often each was the case so far, and how many of those behind walls were sent for a sound, to compare values of `sv_antiWallhackSounds`; when it is turned off, the console says the same. With `sv_antiWallhack 0` it shows what would be hidden. On Prominence everyone in the same part of the map is "in view": hardly any of its walls are of the kind that `sv_antiWallhack` can be sure of, so it hides nobody there. Only while playing, not while dead or watching
* `sv_maxRewind` - Urban Terror moves everyone back to where the shooter saw them before it checks a shot. This is the most milliseconds it goes back, 200 by default, so that players with a high ping can't hit someone who took cover long ago; 0: no limit but the game's own of about a second. A shot goes back by the ping and about 40 ms more, so with 200 those with a ping above about 160 have to aim a little ahead of someone who moves. Only for Urban Terror 4.3's own game
* `sv_pingFloor` - the lowest ping anyone in the game has, in milliseconds: what the server sends to players with a lower one is held back until theirs is that high. 0 (the default): off; 50 is a fair start, 150 the most. It takes a few seconds in the game to get there, a millisecond at a time. Players with a higher ping aren't changed, nor are bots, or whoever plays on the computer that hosts the game from its menu. With it, everyone's ping on the scoreboard is measured exactly, instead of in steps of a server frame (50 ms). Not to be confused with `sv_minPing`, which doesn't let players with a lower ping in. Someone with a changed client could get around it
* `sv_fairMode` - 1: a low ping is no longer an advantage in who shoots first. The server carries out everyone's moves in the order of what was on each player's screen, not in the order they arrive, and shows everyone the world equally late. 0 (the default): off. Works with any client, also the official one, but only on a dedicated server. What it costs: every shot and move counts about as late as the slowest player's (with pings of 20 and 100, about 170 ms after what was on the screen, instead of 80 and 160), so someone with a low ping can be hit a little longer after taking cover. Bots don't wait. It takes a few seconds in the game to get there. It replaces `sv_pingFloor` while it is on. **For servers whose players are trusted:** a client that says it saw something older than it did is found out, but one changed to answer late as well can't be told from a slow connection, and gains more from it than it does without this mode
* `sv_fairModeLimit` - the longest a move waits with `sv_fairMode`, in milliseconds after what was on the player's screen: 200 by default and at most, and never more than `sv_maxRewind`. Only the time that the slowest player needs is used: their ping's half and about 110 more. Those who need more than the limit are still behind, and have to aim a little ahead of someone who moves; the others are even. Someone with a low ping needs more too while there are players with a high one, as the two see the same: with pings of 20 and 100 that is about 125 and 165, so a limit below that makes both late. Spectators don't count. `fairstatus` in the server's console shows how long moves wait and what each player needs
* `bot_smarter` - helps the game's own bots with what they don't do themselves; add up the numbers of what is wanted: 1 opens the ways through doors again that the game shuts for them for good, 2 lets them sprint on long free ways, 4 makes them bandage when no enemy is in sight. 7 (the default): all of it, 0: the bots as the game has them. Unless it is 0, it also puts right a slip in Urban Terror 4.3.4 that keeps the red team's bots from knowing that they have the blue flag, so that they bring it home, bots of both teams don't turn aside for dropped weapons while they carry a flag, and the two nearest bots of a flag carrier's team go with them, unless a player gave them orders; the slip is put right in memory when a map is loaded (but not in a native game module), the game's file stays as it is. The rest works at once, and nothing changes for players
* Bots and walls that only some game types have: the route files (`.aas`) of many maps have such walls always there, so in other game types bots think ways are shut and stand still. When a map starts, the server looks which of these walls are missing and takes `maps/<map>_walls_<number>.aas` if there is one, otherwise the map's own. With `developer 1` it says which file it would have liked. The files themselves aren't part of this repository; docs/engine-notes.md says how to make them
* `sv_soundHints` - for players with this engine who use `cl_soundHint`: 0 forbids it on this server; 1 (the default) leaves it to them whether teammates have marks too; 2: teammates always have, so that a mark doesn't tell who is an enemy. Never turns it on for those who have it off
* `sv_noKnife` - totally removes the knife from the server

### *Client*

* `cl_demoBlink` - make the demo recording string flashing when recording a demo
* `cl_chatArrow` - remove the **>** prefix from every chat message if set to zero
* `cl_drawSpree` - draw the current spree in the hud
* `r_ext_multisample` - smoother edges (MSAA): 0 (off), 2, 4 or 8 samples a pixel; fewer if the graphics card can't, which the console says; takes effect with `vid_restart`. In timed demos at 3840x2160 on a Radeon RX 6700 XT, 2 cost next to nothing, 4 about 3 to 9% of the frames a second, 8 about 20 to 33%. The game's System menu has it on the page "Quality", as "Anti-aliasing"
* `r_vulkanHelper` - 1 (the default): Vulkan is loaded through the small library next to the client, which makes `r_ext_multisample` faster on some graphics cards, and everything on graphics chips that share the computer's memory (14 to 26% less time a frame on an Intel HD 5500 at plain settings and up to 1280x720, 8 to 12% at 1920x1080); 0: directly, should a driver have trouble with it. Takes effect with `vid_restart`. In timed demos of three maps at 3440x1440 on a Radeon RX 6700 XT, effects off, it gave 7 to 24% more frames a second with 8 samples and 2 to 6% with 4. Not used on macOS, nor with Direct3D 12
* `r_supersample` - how many pixels are drawn for one of the screen, in each direction: 1 (as many as it has, the default), more or fewer, from 0.25 to 2; takes effect with `vid_restart`, and works together with `r_ext_multisample`. Below 1, such as 0.75 or 0.5, is for graphics cards that are too slow: the world is drawn with fewer pixels and enlarged, while text and icons stay as sharp as ever; `r_sharpen` helps the rest. In timed demos of two maps at 3440x1440 on a Radeon RX 6700 XT, with `r_ext_multisample 8` and most effects, 0.75 gave about 32 to 37% more frames a second, 0.67 about 46 to 54% and 0.5 about 72 to 100%. Above 1, such as 1.5, everything gets smoother (SSAA), as the pixels are averaged down. Unlike `r_ext_multisample`, that also calms textures that shimmer in the distance; text and icons get slightly softer. Screenshots and videos keep the size of the screen. If the graphics card hasn't enough memory, the console says so and it stays off. In timed demos of one player at 3440x1440 on a Radeon RX 6700 XT, with `r_ext_multisample 8`, 1.5 cost about 23 to 33% of the frames a second and 2 about 57 to 64%. The game's System menu has it on the page "Quality", as "3D Resolution"
* For the weakest graphics cards: with `r_gamma 1` ("Brightness"; the game's default is 1.2), `r_contrast 1`, `r_saturation 1`, and no anti-aliasing and effects, the picture is drawn straight into the window without a last step that all of these need. Where only the graphics card is the limit (measured at 7680x4320 on a Radeon RX 6700 XT) that took about 22 to 35% off the time for a frame. Starts with the next map
* `r_fastGamma` - "Fast Brightness", for the same with any brightness above 1: 0 (off, the default) or 1. Takes effect with the next map. `r_gamma` then goes into each surface as it is drawn instead of into the finished picture, which took 14 to 26% off the time for a frame at the game's brightness, measured as above. The picture is almost the same; smoke, glows and the edges of text can be a little brighter or darker, more so the higher `r_gamma` is. Does nothing with anti-aliasing, effects, or another contrast or colors
* `r_fasterResponse` - "Faster Response", only on Linux with an AMD graphics card: 0 (off, the default) or 1. Can be changed at any time. A card with little to do lowers its clock and then takes longer for each frame. 1 has its driver keep a middle clock while you play a match in a window that has the focus; in the menus, in demos, when you switch away and when the game ends, however it does, the card chooses its clock again. On a Radeon RX 6700 XT at 3440x1440 and 100 frames a second it took the time from a movement of the mouse to the finished picture from 12.5 to 9.4 ms, and the card used about 70 W instead of 40, with its fan on. It is for the whole card, and does nothing if there are two AMD cards (one may be part of the processor) or while another program holds the clock
* `r_preset` - "Preset" on the System menu's page "Quality": 0 ("My Own", the default) or 1 ("Low", for slow computers). 1 turns off anti-aliasing, edge smoothing, sharpening, the anisotropic filter, rounder curves and models, all effects and close-up detail, sets contrast and colors to normal and turns `r_fastGamma` on; the resolution, brightness, texture detail and frame rate stay yours. What you had is kept in `r_ownGraphics`, and 0 brings it back, also after a restart of the game; what you change in the meantime isn't kept. Press Apply (`vid_restart`) after either. With many effects and 8 samples a pixel at 3440x1440, it took the time for a frame from about 10.5 ms to 1.0 to 1.5 on a Radeon RX 6500 XT with a Ryzen 5 3600, and from about 4.7 ms to 0.6 to 1.1 on an RX 6700 XT
* `r_edgeAA` - smoother edges found in the finished picture, text and icons left as they are: 0 (off, the default), 1 (FXAA: one quick pass, which also blurs fine detail a little) or 2 (SMAA). Can be changed at any time. Meant for graphics cards that are too slow for `r_ext_multisample`, or instead of it: SMAA is about as good as 2 samples a pixel, and with 8 it makes edges a little worse. On a Radeon RX 6700 XT at 3440x1440 FXAA takes about 0.15 ms a frame and SMAA about 0.2 to 0.3 ms by themselves, and SMAA about 1 ms with `r_supersample 1.5` and `r_ext_multisample 4`. The game's System menu has it on the page "Quality", as "Edge Smoothing". SMAA is by Jorge Jimenez and others, https://github.com/iryoku/smaa, under the MIT licence (`src/render/shaders/smaa/LICENSE.txt`)
* `r_sharpen` - a sharper picture, text and icons left as they are: 0 (off, the default), 0.35 (low), 0.65 (mid), 1 (high) or anything between. Can be changed at any time. Brings back what `r_edgeAA`, `r_ext_multisample` and `r_supersample` soften, and makes textures clearer. How far a pixel can get brighter or darker than those around it is limited, so edges get only a faint outline, and what is smooth, as sky and dark walls, stays as it is. On a Radeon RX 6700 XT at 3440x1440 with `r_ext_multisample 8`, SMAA and bloom it takes about 0.2 ms a frame. The page "Quality" has it as "Sharpening"
* `r_bloom` - a glow around what is bright, such as the sky, sunlit windows and lamps; text and icons don't glow: 0 (off, the default), 1 (low), 2 (mid), 4 (high) or anything between. Can be changed at any time. On a Radeon RX 6700 XT at 3440x1440 with `r_ext_multisample 4` it takes about 0.25 ms a frame, and about 1 ms with `r_supersample 1.5` too. The glow has an upper limit, and adds less to what is bright already, so that shots in a bright room don't blind
* `r_bloomThreshold` - how bright something has to be for `r_bloom`, 0 to 1 (0.6 by default); with less, light walls glow too
* `r_curveDetail` - how much finer curved surfaces are drawn, near and far: 1 (as before, the default), 2 (fine), 4 (finest) or anything between, up to 8. Takes effect with `vid_restart`. Nothing changes about where shots and players stop. (The game's menus keep setting `r_subdivisions` themselves, so changing that doesn't last)
* `r_smoothModels` - rounder players and weapons: 0 (as they are, the default), 1 (rounder) or anything between, up to 1.5. Can be changed at any time. Helmets, arms, gloves and scopes lose their corners; boxes stay boxes. Only the looks change, not where shots hit. It fades out between 250 and 400 units away, further with a scope. The work is the processor's: in a timed demo of Turnpike on a Radeon RX 6700 XT it takes about 1% of the frame rate at 3440x1440 with `r_ext_multisample 8` and most effects, and 16% at 640x360 without any (1815 to 1521). Maps take about 0.3 seconds longer to load with it. The page "Quality" has it as "Player Models"
* `r_mergeLightmaps` - puts a map's light textures together on a few large ones, so that the processor has less to do: 1 (on, the default) or 0. Takes effect with `vid_restart`. The picture stays the same but for single pixels where walls meet, and now and then for which walls the light of a shot reaches
* `r_sunShafts` - light that comes past what hides the sun or the moon, such as roofs, trees and players: 0 (off, the default), 0.5 (low), 1 (mid), 2 (high) or anything between. Can be changed at any time. The sun is where the picture of the map's sky has it, or its brightest cloud, which many maps' `q3map_sun` isn't; skies without a bright spot have no shafts. The light has an upper limit, as with `r_bloom`. On a Radeon RX 6700 XT at 3440x1440 with `r_ext_multisample 8`, SMAA and bloom it takes about 0.3 ms a frame towards the sun, and nothing away from it
* `r_ssao` - ambient occlusion: less light in corners, under things and wherever surfaces are close to each other: 0 (off, the default), 0.5 (low), 1 (mid), 1.5 (high) or anything between. Can be changed at any time. The sky, the weapon in the player's hands, smoke, glass and other see-through surfaces don't change. On a Radeon RX 6700 XT at 3440x1440 with `r_ext_multisample 4` it takes about 0.9 ms a frame, about 1.4 ms with 8 samples, SMAA and bloom, and about 1.5 ms with 4 and `r_supersample 1.5`. The page "Quality" has it as "Ambient Occlusion"
* `r_ssaoRadius` - how close surfaces have to be for `r_ssao`, in the game's units (48 by default)
* `r_ext_texture_filter_anisotropic` - sharper floors and walls seen at an angle: 0 (off, the default), 1 (as much as `r_ext_max_anisotropy`), or 2, 4, 8 or 16, which sets that too; takes effect with `vid_restart`
* `r_exactTextures` - 1 (the default): textures keep the size they have. 0: those whose sides aren't 64, 128, 256 and so on are resized to that, mostly smaller, as graphics cards needed in 1999 (`r_roundImagesDown` 0: larger). About one in seven textures of the maps that players make is such a one. Takes effect with `vid_restart`
* `r_relief` - the joints of bricks and the grain of wood as if they had depth, lit from the side that the light comes from: 0 (off, the default), 0.5 (low), 1 (mid), 1.5 (high) or anything between, up to 2. Its strength can be changed at any time; switching it on takes effect with `vid_restart` or the next map. Only for maps made for it, which none of the game's own are: they need a picture `name_relief.png` beside a texture `name`, and to be lit with `q3map2 -light -deluxe` (see `docs/engine-notes.md`); all others look as ever. On a Radeon RX 6700 XT at 3440x1440 with `r_ext_multisample 8` and the other effects it takes about a twelfth of the frame rate on such a map, and with 16 pictures of 1024x1024 about 130 MB of the card's memory. The page "Effects" has it as "Surface Relief"
* `r_textureDetail` - a fine grain on the map's walls and floors seen from close up, where their textures are blurred: 0 (off, the default), 0.5 (low), 1 (mid), 2 (high) or anything between. Posters, signs, doors and the sides of boxes are left without it. Can be changed at any time. It is made up, not in the map's files. On a Radeon RX 6700 XT at 3440x1440 with `r_ext_multisample 8` and the other effects it takes about a twelfth of the frame rate, as much for 2 as for 1. The page "Effects" has it as "Close-up Detail"
* `r_plantSway` - how much trees, bushes, grass and flowers sway in the wind: 0 (off, the default), 1 (light: treetops move up to 2 units), 2 (strong) or anything between, up to 4. Plants that a map already moves are left as they are, and ivy and vines stay on their walls. So do lawns, plants joined to a wall, and trees that a map has many of in one piece. Low plants hardly move. Swaying plants take no bullet marks. It can be changed without `vid_restart`
* `r_softSmoke` - smoke, explosions and other pictures that face the camera fade where they meet the map, instead of being cut off along a line: 0 (off, the default) or 1; values between fade over a shorter distance. Can be changed at any time. The small puffs and sparks where bullets hit don't fade. Smoke in front of a player hides as much of them as before. The page "Quality" has it as "Soft Smoke"
* `r_playerShadows` - players cast shadows on the map around them: 0 (off, the default), 0.5 (light), 1 (dark) or anything between. Can be changed at any time. The light comes from the side the map's sun is on, and a shadow is weaker where the map is dark already. It ends at the first floor or wall that the map draws behind the player, so that nobody shows through one; but a shadow that falls around a corner can be seen before its player, as in life. The 16 nearest players within 2048 units have one. The player's own shadow shows too. On a Radeon RX 6700 XT at 3440x1440 with `r_ext_multisample 8`, SMAA and bloom it takes about 1 ms a frame, with one player or several. The game's round shadow under the feet is another setting, `cg_shadows`. The page "Quality" has it as "Player Shadows"
* `r_shine` - polished wood, marble, glazed tiles and painted windows reflect what is around them: 0 (off, the default), 0.5 (low), 1 (mid), 1.5 (high) or anything between, up to 4. Can be changed at any time. Which textures shine is a list picked by eye (`src/render/shine_list.zig`), so it shows most on maps with such floors, such as Firingrange, Suburbs, Abbey, Turnpike and Tombs, and hardly on others; a map that isn't one of the game's own has none unless it uses the same textures. Only what is on the screen can be reflected: towards its edges a reflection fades. Water, metal and glass that can be seen through don't reflect. On a Radeon RX 6700 XT at 3440x1440 a view full of polished floor takes 0.6 to 1 ms more a frame. The page "Quality" has it as "Reflections"
* `r_contrast` - 1 (as the game has it, the default), 0.5 (soft) to 2 (hard). Can be changed at any time. Black and white stay what they are and nothing gets cut off at them: what is between bends away from the middle. It covers the whole screen, text and icons too, after `r_gamma` ("Brightness")
* `r_saturation` - how strong colors are: 1 (as the game has it, the default), 0 (grey) to 2. Can be changed at any time, and covers the whole screen
* Smooth shades no longer show steps, most visible in the dark with a high `r_gamma`: the picture is drawn with ten bits a color where the graphics card can, and what lies between two of the screen's eight-bit steps becomes a fine, fixed pattern of both. Screenshots and videos have the same picture as the window. On a Radeon RX 6700 XT at 3440x1440 with `r_ext_multisample 8`, SMAA and bloom it all takes about 0.1 ms a frame
* `r_gunScale` - how large the weapon in the player's hands is drawn: 1 (as the game has it, the default) down to 0.3, on top of the game's own "Smaller Gun" (`cg_gunSize`). It shrinks towards the middle of the lower edge, with the hands, the muzzle flash and the shells. Can be changed at any time. The gun's page of the game options has it as "Gun Size"
* The System menu's pages "Quality" and "Effects" are the engine's (`src/qcommon/system_menu.zig`), and have these and `r_dlightMode`. "Color Depth", "Texture Quality" and "Compress Textures", which only OpenGL used, are gone from "Graphics". The options' gun page has "Gun Size" (`r_gunScale`). The mouse sensitivity slider goes from 0.5 to 10 instead of 1 to 30; the console still takes any value. A menu other than that of Urban Terror 4.3 stays as it is
* `r_alphaToCoverage` - with `r_ext_multisample`, smooth edges also for what is cut out of its texture by the alpha: leaves, fences, grates. 1 (the default) or 0; takes effect with `vid_restart`
* `r_dlightMode` - how muzzle flashes, explosions and other moving lights fall on the map. 1 (the default): worked out for each pixel from its distance and the angle of the surface, with a soft edge. 0: as in Quake 3, a small picture of a light stretched over each surface, with `r_dlightBacks` for the sides facing away. Can be changed at any time
* `r_dlightBrightness` - how bright the lights of `r_dlightMode 1` are on the map, 0 to 7. 2 is the default; 1 is about as bright as in Quake 3, and higher values show less of the texture of pale walls close to a flash (some already at 2, many at 4). Can be changed at any time
* `r_modelLight` - what works out the light on players, weapons and other models. 1 (the default): the graphics card, which saves a few percent of the processor's time. 0: the processor, as in Quake 3. The picture is the same but for rounding. Can be changed at any time
* `r_mergeLayers` - 1 (the default): weapons and shiny parts of players, which have three layers (their texture, a reflection, and the texture again where it is dull), are drawn once. 0: three times, as in Quake 3. The picture is the same but for rounding. Can be changed at any time
* `r_mapOnCard` - 1 (the default): what never changes of the map is kept in the graphics card's memory, so the processor needn't copy it for every frame. 0: it is copied, as in Quake 3. The picture is the same. Takes effect with `vid_restart`
* `r_modelsOnCard` - 1 (the default): the same for models that have only one pose, as all weapons do. 0: they are copied for every frame. The picture is the same. Takes effect with `vid_restart`
* `r_compressTextures` - 1 (the default): textures are kept compressed in the graphics card's memory (BC1 and BC3), so it has far less to fetch, which helps slow graphics chips most, and maps with large textures. Up close there can be a little more grain in the colours; skies, menus and small textures stay as they are. 0: as in Quake 3. Takes effect with `vid_restart`
* `r_gpuThread` - 1 (the default): a second thread hands the frames to the graphics card while the next one is prepared, which takes work off the processor core that the game runs on; it rests while the graphics card or the screen is what frames wait for (which it finds out by trying, now and then, for a few frames). 0, or with a single core: one thread does it all. The picture is the same. Takes effect with `vid_restart`
* `s_headphones` - 1: other players' and the map's sounds are filtered as your two ears would hear them, so that ahead, behind, above and below sound different on headphones; 0 (the default) leaves them to `dmaHD_mixer`. For headphones only: over loudspeakers it sounds wrong. Sounds carry as far as without it, and your own stay as they are. Can be changed at any time. The page "Sound" has it as "Headphones", where "dmaHD Enabled", which did nothing any more, was
* `cl_damageHint` - 1: a red arc around the crosshair shows from which side you are hit (the top is ahead of you, the bottom behind); 2: the edge of the screen flashes red on that side instead; 3: a red arrow at the edge of the screen points to that side; 4: the arc of 1 on a much wider circle; 0 (the default): off. Also "Damage Direction" in the general settings. Bleeding has no side, and two hits alike in a row can show as one
* `cl_soundHint` - marks around the crosshair show from which side you hear enemies (1) or everyone (2), white for steps and heavy breathing and yellow for shots, with a tick outside of the mark when they are well above you and inside when well below; 0 (the default): off. Also "Sound Direction" in the general settings. Only for what is loud enough to hear, and only roughly; a server with this engine can forbid it or have it show everyone (`sv_soundHints`)
* `cl_graph` - small graphs over the game. 1: how long each of the last 240 frames took, and what with: the game itself, drawing the picture, waiting for the graphics card (or the screen), and waiting for `com_maxfps`, whose limit is the thin line ("top" is how many milliseconds the graph goes up to). Much "card" means lower graphics settings would help, much "game" or "picture" that the processor is what is slow. 2: the last 120 updates from the server: your ping, red marks for those that were lost, and below that how late each one came ("rate low": the server holds them back for your `rate`); not in demos. 3: both. 0 (the default): off. Can be changed at any time. Also "Graphs" on the options' page "Meter Settings", with "Graphs Position" and "Graphs Size" below it
* `cl_graphSpeed` - 1: a graph of how fast you are in the last 120 updates from the server, just above where the game's own speed meter (`cg_speedo`) is: blue on the ground, orange in the air, with your speed now and the most of those shown ("top" is what the graph goes up to). It is counted as that meter does, in its unit: along the ground, without falling or climbing. It follows the server's updates, so it is behind by your ping. Works in demos, and shows whoever you are watching. 0 (the default): off. Also "Speed Graph" on the options' page "Meter Settings"
* `cl_graphCorner` - where those of `cl_graph` are: 0 top left, 1 right, below the flags and the game's own netgraph (the default), 2 bottom left, 3 bottom right
* `cl_graphSize` - how large: 1 small (the default: 248 pixels wide at 1440 lines), 2 medium, 3 large. Never less than one pixel for each frame, so on small screens 1 and 2 can be the same
* `cl_fpsLog` - 1: when a map ends, a line about how fast it ran is printed in the console and added to `fps.csv` in the game's folder (`~/.q3a/q3ut4` on Linux), which any spreadsheet opens: frames a second, the same for the slowest 1% and 0.1%, the longest frame, stutters, and where and when it was slowest. `work_ms` and `card_ms` are how long the processor and the graphics card need for a frame, so that maps can be told apart also when `com_maxfps` makes them all run the same; `card_ms` is empty if the card is busy all the time, when `work_ms` has the waiting for it. Loading, pauses, recorded videos and time in another window don't count. 0 (the default): off

## Credits

* [FrozenSand](https://github.com/Barbatos/ioq3-for-UrbanTerror-4) (for being so horribly incompetent to make this nesssary) 
* [Rambetter](https://github.com/Rambetter)
* [clearskies](https://github.com/anthonynguyen)
* [mickael9](https://bitbucket.org/mickael9)
* [Slackin] & RJC862003 for orginal snaps sv_fps unlock concept 
* Daniele Pantaleone [https://github.com/danielepantaleone] for awesome sever centric fork of iourt
* Pugbot.net for public testing
* Bill Gardner and Keith Martin of the MIT Media Lab, whose [measurements of a dummy head's ears](https://sound.media.mit.edu/resources/KEMAR.html) `s_headphones` uses
