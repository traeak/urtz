//! Root of the client-only Zig library: SDL3 platform layer (window, input,
//! audio), the SDL3 GPU renderer backend and the image decoders.
comptime {
    _ = @import("platform/root.zig");
    _ = @import("render/gpu.zig");
    _ = @import("render/rhi.zig"); // the seam between the renderer and gpu.zig (was tr_rhi_gpu.c)
    _ = @import("render/backend.zig"); // draws a frame's commands (was tr_backend.c)
    _ = @import("render/commands.zig"); // what the back end is to draw (was tr_cmds.c)
    _ = @import("render/scene.zig"); // what the game wants in a picture (was tr_scene.c)
    _ = @import("render/main.zig"); // the views of a frame, the list of surfaces (was tr_main.c)
    _ = @import("render/world.zig"); // the map's surfaces in a view (was tr_world.c)
    _ = @import("render/light.zig"); // the lights that reach what (was tr_light.c)
    _ = @import("render/bsp.zig"); // world map loading (was tr_bsp.c)
    _ = @import("render/image.zig"); // images (was tr_image.c)
    _ = @import("render/shade.zig"); // drawing with shaders (was tr_shade.c, tr_shade_calc.c)
    _ = @import("render/surface.zig"); // surfaces into the batch (was tr_surface.c)
    _ = @import("render/shader.zig"); // the shader system (was tr_shader.c)
    _ = @import("render/model.zig"); // model loading (was tr_model.c)
    _ = @import("render/mesh.zig"); // MD3 drawing (was tr_mesh.c)
    _ = @import("image"); // src/image: JPEG, TGA, BMP, PCX and PNG decoding
    _ = @import("sound/mixer.zig"); // the dmaHD sound mixer (was snd_dma.c, snd_dmahd.c)
    _ = @import("sound/codec.zig"); // WAV and Ogg Vorbis decoding (was snd_codec*.c)
    _ = @import("sound/main.zig"); // S_Init and the S_* calls (was snd_main.c)
    _ = @import("client/cinematic.zig"); // RoQ cinematics (was cl_cin.c)
    _ = @import("client/parse.zig"); // server messages (was cl_parse.c, cl_net_chan.c)
    _ = @import("client/cgame.zig"); // the cgame VM's system calls, server time (was cl_cgame.c)
    _ = @import("client/ui.zig"); // the ui VM's system calls, the server lists (was cl_ui.c)
    _ = @import("client/input.zig"); // input into usercmds, the client's packets (was cl_input.c)
    _ = @import("client/keys.zig"); // keys, bindings, the edit fields, the history (was cl_keys.c)
    _ = @import("client/console.zig"); // the console (was cl_console.c)
    _ = @import("client/scrn.zig"); // drawing to the screen, the frame (was cl_scrn.c)
    _ = @import("client/avi.zig"); // recording video (was cl_avi.c)
    _ = @import("client/main.zig"); // the client's start, frame and end (was cl_main.c)
    _ = @import("client/servers.zig"); // the server browser (was in cl_main.c)
    _ = @import("client/connect.zig"); // connecting, reliable commands, packets, missing maps (was in cl_main.c)
    _ = @import("client/demo.zig"); // recording and playing demos (was in cl_main.c)
    _ = @import("client/download.zig"); // downloading maps (was cl_curl.c and libcurl)
}
