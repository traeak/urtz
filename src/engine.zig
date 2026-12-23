//! Root of the Zig half of the engine. Each imported file exports C-ABI
//! symbols that replace a legacy C translation unit.
const builtin = @import("builtin");

comptime {
    _ = @import("md4.zig"); // replaces code/qcommon/md4.c
    _ = @import("md5.zig"); // replaces code/qcommon/md5.c
    _ = @import("pk3"); // src/fs/pk3.zig, replaces code/qcommon/unzip.c
    _ = @import("msg"); // src/net/msg_c.zig, replaces code/qcommon/msg.c and huffman.c
    _ = @import("cm/load.zig"); // replaces code/qcommon/cm_load.c (BSP collision maps)
    _ = @import("cm/query.zig"); // replaces code/qcommon/cm_test.c (leaf, contents, PVS and area queries)
    _ = @import("cm/boxtrace.zig"); // replaces code/qcommon/cm_trace.c (box, point and capsule traces)
    _ = @import("cm/sight.zig"); // who can be seen past the map's walls (sv_antiWallhack)
    _ = @import("cm/patchcollide.zig"); // replaces code/qcommon/cm_patch.c and cm_polylib.c (curved surfaces)
    _ = @import("vm"); // replaces code/qcommon/vm.c and vm_interpreted.c
    _ = @import("qcommon/common.zig"); // replaces code/qcommon/common.c (errors, events, the start, the frame; memory.zig, complete.zig)
    _ = @import("qcommon/net_ip.zig"); // replaces code/qcommon/net_ip.c (the sockets, SOCKS, a server's sleep)
    _ = @import("qcommon/files.zig"); // replaces code/qcommon/files.c (the search path, files and pk3s, pure servers)
    _ = @import("qcommon/q_math.zig"); // replaces code/qcommon/q_math.c (vectors, angles, planes, bounds)
    _ = @import("qcommon/q_shared.zig"); // replaces code/qcommon/q_shared.c (tokens, strings, info strings)
    _ = @import("qcommon/net_chan.zig"); // replaces code/qcommon/net_chan.c (the channel, the loopback, sending)
    _ = @import("qcommon/cmd.zig"); // replaces code/qcommon/cmd.c (the command buffer, the tokenizer, the commands)
    _ = @import("qcommon/cvar.zig"); // replaces code/qcommon/cvar.c (the cvars)
    _ = @import("server/init.zig"); // replaces code/server/sv_init.c (starting and stopping the server, configstrings, client slots)
    _ = @import("server/bot.zig"); // replaces code/server/sv_bot.c (bots' slots, the engine for the bot library, debug polygons)
    _ = @import("server/game.zig"); // replaces code/server/sv_game.c (the game VM and its system calls)
    _ = @import("server/world.zig"); // replaces code/server/sv_world.c (where the entities are)
    _ = @import("server/snapshot.zig"); // replaces code/server/sv_snapshot.c (what each client is sent)
    _ = @import("server/client.zig"); // replaces code/server/sv_client.c (connecting, commands, downloads, moves)
    _ = @import("server/main.zig"); // replaces code/server/sv_main.c (packets, rcon, masters, the frame)
    _ = @import("server/ccmds.zig"); // replaces code/server/sv_ccmds.c (the operator's commands, server-side demos)
    _ = @import("server/net_chan.zig"); // replaces code/server/sv_net_chan.c
    _ = @import("botlib/script.zig"); // replaces code/botlib/l_script.c (the bot library's lexer)
    _ = @import("botlib/precomp.zig"); // replaces code/botlib/l_precomp.c (its precompiler, which reads the menus)
    _ = @import("botlib/route.zig"); // replaces code/botlib/be_aas_route.c (route finding through the AAS clusters)
    _ = @import("botlib/routealt.zig"); // replaces code/botlib/be_aas_routealt.c (alternative routes)
    _ = @import("botlib/sample.zig"); // replaces code/botlib/be_aas_sample.c (points, traces and entity links in the AAS)
    _ = @import("botlib/move.zig"); // replaces code/botlib/be_aas_move.c (movement prediction)
    _ = @import("botlib/reach.zig"); // replaces code/botlib/be_aas_reach.c (reachability between areas)
    _ = @import("botlib/aasmain.zig"); // replaces code/botlib/be_aas_main.c (the AAS world, loading and frames)
    _ = @import("botlib/aasfile.zig"); // replaces code/botlib/be_aas_file.c (reading and writing .aas files)
    _ = @import("botlib/bspq3.zig"); // replaces code/botlib/be_aas_bspq3.c (the BSP's traces and entities)
    _ = @import("botlib/entity.zig"); // replaces code/botlib/be_aas_entity.c (the game's entities for the bots)
    _ = @import("botlib/cluster.zig"); // replaces code/botlib/be_aas_cluster.c (areas grouped into clusters)
    _ = @import("botlib/optimize.zig"); // replaces code/botlib/be_aas_optimize.c (dropping geometry before writing)
    _ = @import("botlib/debug.zig"); // replaces code/botlib/be_aas_debug.c (debug lines and polygons)
    _ = @import("botlib/memory.zig"); // replaces code/botlib/l_memory.c (blocks from the engine's zone and hunk)
    _ = @import("botlib/libvar.zig"); // replaces code/botlib/l_libvar.c (the library's variables)
    _ = @import("botlib/log.zig"); // replaces code/botlib/l_log.c (its log file; the writing is in l_logwrite.c)
    _ = @import("botlib/crc.zig"); // replaces code/botlib/l_crc.c (CRC-16)
    _ = @import("botlib/lstruct.zig"); // replaces code/botlib/l_struct.c (structures read from and written to scripts)
    _ = @import("botlib/weight.zig"); // replaces code/botlib/be_ai_weight.c (fuzzy weights)
    _ = @import("botlib/weap.zig"); // replaces code/botlib/be_ai_weap.c (the weapon AI)
    _ = @import("botlib/gen.zig"); // replaces code/botlib/be_ai_gen.c (genetic selection)
    _ = @import("botlib/character.zig"); // replaces code/botlib/be_ai_char.c (bot characters)
    _ = @import("botlib/goal.zig"); // replaces code/botlib/be_ai_goal.c (item goals, map locations and camp spots)
    _ = @import("botlib/travel.zig"); // replaces code/botlib/be_ai_move.c (the bots' movement along reachabilities)
    _ = @import("botlib/chat.zig"); // replaces code/botlib/be_ai_chat.c (the bots' chat)
    _ = @import("botlib/action.zig"); // replaces code/botlib/be_ea.c (the bots' elementary actions)
    _ = @import("botlib/interface.zig"); // replaces code/botlib/be_interface.c (the library's table, setup and shutdown)
    if (builtin.os.tag != .windows) _ = @import("sys/unix.zig"); // replaces code/unix/unix_shared.c and linux_signals.c (time, paths, directories, signals)
    if (builtin.os.tag != .windows) _ = @import("sys/unix_main.zig"); // replaces code/unix/unix_main.c (start, end, terminal, events)
    if (builtin.os.tag == .windows) _ = @import("sys/windows.zig"); // replaces code/win32/win_sys.c
    if (builtin.os.tag == .windows) _ = @import("sys/windows_main.zig"); // the same
    _ = @import("net/netsim.zig"); // replaces the packet queue in net_chan.c
    _ = @import("net/netstats.zig"); // cl_netstats / sv_netstats telemetry
    _ = @import("net/timesync.zig"); // CL_AdjustTimeDelta decision (cl_timeSync)
}
