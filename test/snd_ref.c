/*
 * The reference for src/sound/mixer_test.zig: one of the C mixer's files
 * (REF_FILE), built with its globals renamed ref_* (snd_ref_names.h).
 * build.zig compiles this once for each file.
 */
#include "snd_ref_names.h"
#include REF_FILE
