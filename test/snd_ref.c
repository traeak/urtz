/*
 * The reference for src/sound/mixer_test.zig: one of the C mixer's files
 * (REF_FILE), built with its globals renamed ref_* (snd_ref_names.h).
 * build.zig compiles this once for each file.  (snd_dma.c lets go of the
 * sounds at S_Base_Shutdown, as mixer.zig does.)
 */
#include "snd_ref_names.h"
#include REF_FILE
