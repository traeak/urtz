/*
 * The reference for src/sound/main_test.zig: code/client/snd_main.c with
 * its globals renamed ref_*, so it builds beside src/sound/main.zig.
 */
#define S_Init ref_S_Init
#define S_Shutdown ref_S_Shutdown
#define S_StartSound ref_S_StartSound
#define S_StartLocalSound ref_S_StartLocalSound
#define S_StartBackgroundTrack ref_S_StartBackgroundTrack
#define S_StopBackgroundTrack ref_S_StopBackgroundTrack
#define S_RawSamples ref_S_RawSamples
#define S_StopAllSounds ref_S_StopAllSounds
#define S_ClearLoopingSounds ref_S_ClearLoopingSounds
#define S_AddLoopingSound ref_S_AddLoopingSound
#define S_AddRealLoopingSound ref_S_AddRealLoopingSound
#define S_StopLoopingSound ref_S_StopLoopingSound
#define S_Respatialize ref_S_Respatialize
#define S_UpdateEntityPosition ref_S_UpdateEntityPosition
#define S_Update ref_S_Update
#define S_DisableSounds ref_S_DisableSounds
#define S_BeginRegistration ref_S_BeginRegistration
#define S_RegisterSound ref_S_RegisterSound
#define S_ClearSoundBuffer ref_S_ClearSoundBuffer
#define S_SoundInfo ref_S_SoundInfo
#define S_SoundList ref_S_SoundList
#define S_Play_f ref_S_Play_f
#define S_Music_f ref_S_Music_f
#define s_volume ref_s_volume
#define s_musicVolume ref_s_musicVolume
#define s_doppler ref_s_doppler
#define s_backend ref_s_backend
#include "../code/client/snd_main.c"
