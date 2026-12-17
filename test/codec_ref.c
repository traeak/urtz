/*
 * The reference for src/sound/codec_test.zig: one of the C codec files
 * (REF_FILE: snd_codec.c, snd_codec_wav.c or snd_codec_ogg.c), built with
 * its globals renamed ref_* (codec_ref_names.h).  build.zig compiles this
 * once for each file.
 */
#include "codec_ref_names.h"
#include REF_FILE
