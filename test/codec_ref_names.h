/*
 * Every global of the C sound codecs (snd_codec.c, snd_codec_wav.c,
 * snd_codec_ogg.c), renamed ref_*, so the C builds beside
 * src/sound/codec.zig, which exports the unrenamed ones.
 */
#define S_CodecInit ref_S_CodecInit
#define S_CodecShutdown ref_S_CodecShutdown
#define S_CodecRegister ref_S_CodecRegister
#define S_CodecLoad ref_S_CodecLoad
#define S_CodecOpenStream ref_S_CodecOpenStream
#define S_CodecCloseStream ref_S_CodecCloseStream
#define S_CodecReadStream ref_S_CodecReadStream
#define S_CodecUtilOpen ref_S_CodecUtilOpen
#define S_CodecUtilClose ref_S_CodecUtilClose
#define wav_codec ref_wav_codec
#define S_WAV_CodecLoad ref_S_WAV_CodecLoad
#define S_WAV_CodecOpenStream ref_S_WAV_CodecOpenStream
#define S_WAV_CodecCloseStream ref_S_WAV_CodecCloseStream
#define S_WAV_CodecReadStream ref_S_WAV_CodecReadStream
#define ogg_codec ref_ogg_codec
#define S_OGG_CodecLoad ref_S_OGG_CodecLoad
#define S_OGG_CodecOpenStream ref_S_OGG_CodecOpenStream
#define S_OGG_CodecCloseStream ref_S_OGG_CodecCloseStream
#define S_OGG_CodecReadStream ref_S_OGG_CodecReadStream
#define S_OGG_Callback_read ref_S_OGG_Callback_read
#define S_OGG_Callback_seek ref_S_OGG_Callback_seek
#define S_OGG_Callback_close ref_S_OGG_Callback_close
#define S_OGG_Callback_tell ref_S_OGG_Callback_tell
#define S_OGG_Callbacks ref_S_OGG_Callbacks
