/*
 * The client state src/sound/mixer.zig reads, which is easier to reach
 * from C than to lay out in Zig: the frame count (for looping sounds'
 * Doppler) and the video recorder's leftover sound time.
 */
#include "client.h"

int S_Glue_FrameCount( void ) {
	return cls.framecount;
}

float *S_Glue_AviSoundFrameRemainder( void ) {
	return &clc.aviSoundFrameRemainder;
}
