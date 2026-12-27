/*
 * The engine around the sound mixer for src/sound/mixer_test.zig, and the
 * scenario both mixers run through their soundInterface_t: the C (side 0,
 * test/snd_ref.c, every global renamed ref_*) and the Zig (side 1).
 *
 * Everything the mixers call is here and deterministic: the clock, the
 * device's ring and its read position, cvars, sounds (made up from their
 * names), music streams, the video recorder.  After every operation the
 * driver records a digest of the side's state: the ring, the sound
 * clocks, every channel, the looping sounds, the sounds, what it printed,
 * what it gave the recorder, and whether it raised an error.
 */
#include <setjmp.h>
#include <math.h>
#include "../code/client/client.h"
#include "../code/client/snd_local.h"
#include "../code/client/snd_codec.h"

clientStatic_t cls;
clientConnection_t clc;
cvar_t *cl_aviFrameRate;
cvar_t *s_volume, *s_musicVolume, *s_doppler;

/* ---- the C mixer's state, and the Zig's (snd_set_zig_state) ---- */

qboolean ref_S_Base_Init( soundInterface_t *si );
qboolean S_Base_Init( soundInterface_t *si );
extern dma_t ref_dma, dma;
extern int ref_s_paintedtime, ref_s_soundtime, ref_s_rawend, s_paintedtime, s_soundtime, s_rawend;
extern channel_t ref_s_channels[MAX_CHANNELS], ref_loop_channels[MAX_CHANNELS];
extern int ref_numLoopChannels;
extern loopSound_t ref_loopSounds[MAX_GENTITIES];
extern sfx_t ref_s_knownSfx[];
extern int ref_s_numSfx, ref_g_dmaHD_allocatedsoundmemory;

typedef struct {
	qboolean (*init)( soundInterface_t *si );
	dma_t *dma;
	int *painted, *soundtime, *rawend;
	channel_t *channels, *loops;
	int *numLoops;
	loopSound_t *loopSounds;
	sfx_t *known;
	int *numSfx, *allocated;
} side_t;

static side_t sides[2] = {
	{ ref_S_Base_Init, &ref_dma, &ref_s_paintedtime, &ref_s_soundtime, &ref_s_rawend,
	  ref_s_channels, ref_loop_channels, &ref_numLoopChannels, ref_loopSounds,
	  ref_s_knownSfx, &ref_s_numSfx, &ref_g_dmaHD_allocatedsoundmemory },
	{ S_Base_Init, &dma, &s_paintedtime, &s_soundtime, &s_rawend },
};

void snd_set_zig_state( channel_t *channels, channel_t *loops, int *numLoops, loopSound_t *loopSounds,
		sfx_t *known, int *numSfx, int *allocated ) {
	sides[1].channels = channels;
	sides[1].loops = loops;
	sides[1].numLoops = numLoops;
	sides[1].loopSounds = loopSounds;
	sides[1].known = known;
	sides[1].numSfx = numSfx;
	sides[1].allocated = allocated;
}

/* ---- hashing ---- */

static unsigned fnv( unsigned h, const void *p, size_t n ) {
	const unsigned char *b = p;
	while ( n-- ) { h ^= *b++; h *= 16777619u; }
	return h;
}
#define HASH(h, v) ( (h) = fnv( (h), &(v), sizeof(v) ) )

static unsigned print_hash, avi_hash, err_hash;

/* ---- the engine ---- */

static int stub_time;
static int stub_dmapos;
static int stub_recording;
static jmp_buf op_jmp;
static int op_jmp_set;

int Com_Milliseconds( void ) { return stub_time; }

static void print( const char *fmt, va_list ap ) {
	char buf[4096];
	vsnprintf( buf, sizeof( buf ), fmt, ap );
	if ( !strcmp( buf, "Sound memory manager started\n" ) ) return;	/* the C's dropped pool */
	print_hash = fnv( print_hash, buf, strlen( buf ) );
}

void QDECL Com_Printf( const char *fmt, ... ) { va_list ap; va_start( ap, fmt ); print( fmt, ap ); va_end( ap ); }
void QDECL Com_DPrintf( const char *fmt, ... ) { va_list ap; va_start( ap, fmt ); print( fmt, ap ); va_end( ap ); }

void QDECL Com_Error( int level, const char *fmt, ... ) {
	char buf[4096];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( buf, sizeof( buf ), fmt, ap );
	va_end( ap );
	err_hash = fnv( err_hash ^ (unsigned)level, buf, strlen( buf ) ) | 1;
	if ( !op_jmp_set ) abort();
	longjmp( op_jmp, 1 );
}

int Q_stricmpn( const char *s1, const char *s2, int n ) {
	int c1, c2;
	do {
		c1 = *s1++;
		c2 = *s2++;
		if ( !n-- ) return 0;
		if ( c1 != c2 ) {
			if ( c1 >= 'a' && c1 <= 'z' ) c1 -= ( 'a' - 'A' );
			if ( c2 >= 'a' && c2 <= 'z' ) c2 -= ( 'a' - 'A' );
			if ( c1 != c2 ) return c1 < c2 ? -1 : 1;
		}
	} while ( c1 );
	return 0;
}
int Q_stricmp( const char *s1, const char *s2 ) { return Q_stricmpn( s1, s2, 99999 ); }
void Q_strncpyz( char *dest, const char *src, int destsize ) {
	if ( dest != src )	/* snd_dma.c copies a looping track's name onto itself */
		strncpy( dest, src, destsize - 1 );
	dest[destsize - 1] = 0;
}

static cvar_t cvars[64];
static char cvar_names[64][64], cvar_strings[64][64];
static int num_cvars;

static cvar_t *find_cvar( const char *name ) {
	int i;
	for ( i = 0; i < num_cvars; i++ ) if ( !Q_stricmp( cvars[i].name, name ) ) return &cvars[i];
	return NULL;
}
static void set_cvar( cvar_t *v, const char *value ) {
	Q_strncpyz( v->string, value, 64 );
	v->value = atof( value );
	v->integer = atoi( value );
	v->modified = qtrue;
	v->modificationCount++;
}
cvar_t *Cvar_Get( const char *name, const char *value, int flags ) {
	cvar_t *v = find_cvar( name );
	if ( v ) return v;
	if ( num_cvars == 64 ) abort();
	v = &cvars[num_cvars];
	Q_strncpyz( cvar_names[num_cvars], name, 64 );
	v->name = cvar_names[num_cvars];
	v->string = cvar_strings[num_cvars];
	v->flags = flags;
	num_cvars++;
	set_cvar( v, value );
	return v;
}
void Cvar_Set( const char *name, const char *value ) {
	cvar_t *v = find_cvar( name );
	if ( !v ) v = Cvar_Get( name, value, 0 );
	set_cvar( v, value );
}
static void set_cvarf( const char *name, float value ) {
	char buf[64];
	snprintf( buf, sizeof( buf ), "%g", value );
	Cvar_Set( name, buf );
}

static xcommand_t devlist_cmd;
void Cmd_AddCommand( const char *name, xcommand_t f ) { if ( !strcmp( name, "s_devlist" ) ) devlist_cmd = f; }
void Cmd_RemoveCommand( const char *name ) { (void)name; }

void Z_Free( void *p ) { free( p ); }
void *Hunk_AllocateTempMemory( int size ) { (void)size; abort(); }
void Hunk_FreeTempMemory( void *p ) { (void)p; abort(); }
#ifdef Snd_Memset	/* a macro for Com_Memset on some platforms */
#undef Snd_Memset
#endif
void Snd_Memset( void *dest, const int val, const size_t count ) { memset( dest, val, count ); }

qboolean CL_VideoRecording( void ) { return stub_recording; }
void CL_WriteAVIAudioFrame( const byte *data, int size ) { avi_hash = fnv( avi_hash ^ (unsigned)size, data, size ); }

static unsigned name_hash( const char *s ) {
	unsigned h = 2166136261u;
	for ( ; *s; s++ ) { h ^= (unsigned char)tolower( *s ); h *= 16777619u; }
	return h;
}

/* name_dmahd.ext exists for some names (and "exists" as 2, which the C's
 * == qtrue ignores, for others) */
int FS_FOpenFileRead( const char *name, fileHandle_t *file, qboolean unique ) {
	unsigned h = name_hash( name );
	(void)unique;
	if ( file ) abort();
	if ( !strstr( name, "_dmahd" ) ) return 0;
	return ( h % 3 == 0 ) ? 1 : ( h % 3 == 1 ) ? 2 : 0;
}

/* ---- sounds: made up from their names ---- */

static unsigned lcg( unsigned *s ) { *s = *s * 1664525u + 1013904223u; return *s >> 8; }

int snd_odd_rate = -99;	/* for the test of rates no file should have */

void *S_CodecLoad( const char *name, snd_info_t *info ) {
	static const int rates[] = { 11025, 22050, 44100, 8000, 48000, 32000 };
	unsigned h = name_hash( name ), s = h;
	byte *data;
	int i, n, kind;
	if ( strstr( name, "missing" ) ) return NULL;
	info->rate = snd_odd_rate != -99 ? snd_odd_rate : rates[h % 6];
	info->width = ( h >> 3 ) & 1 ? 2 : 1;
	info->channels = ( h >> 4 ) & 1 ? 2 : 1;
	info->samples = strstr( name, "empty" ) ? 0 : strstr( name, "one" ) ? 1 : strstr( name, "two" ) ? 2 : 3 + (int)( ( h >> 5 ) % 6000 );
	info->dataofs = ( h >> 17 ) % 64;
	info->size = info->samples * info->width * info->channels;
	n = info->dataofs + info->size;
	data = malloc( n + 1 );
	kind = ( h >> 11 ) % 4;	/* noise, a loud sine, clipping, near silence */
	for ( i = 0; i < info->dataofs; i++ ) data[i] = lcg( &s );
	for ( i = 0; i < info->samples * info->channels; i++ ) {
		int v;
		switch ( kind ) {
		case 0: v = (int)( lcg( &s ) & 0xffff ) - 32768; break;
		case 1: v = (int)( 30000.0 * sin( i * 0.05 * ( 1 + ( h & 7 ) ) ) ); break;
		case 2: v = ( lcg( &s ) & 1 ) ? 32767 : -32768; break;
		default: v = (int)( lcg( &s ) % 64 ) - 32; break;
		}
		if ( info->width == 2 ) {
			short sv = (short)v;
			memcpy( data + info->dataofs + i * 2, &sv, 2 );
		} else {
			data[info->dataofs + i] = (byte)( ( v >> 8 ) + 128 );
		}
	}
	return data;
}

/* music: a length and a format from the name, bytes from the position */
snd_stream_t *S_CodecOpenStream( const char *name ) {
	static const int rates[] = { 22050, 44100, 11025 };
	unsigned h = name_hash( name );
	snd_stream_t *s;
	if ( strstr( name, "missing" ) ) return NULL;
	s = calloc( 1, sizeof( *s ) );
	s->info.rate = rates[h % 3];
	s->info.width = ( h >> 2 ) % 5 ? 2 : 1;
	s->info.channels = ( h >> 5 ) % 4 ? 2 : 1;
	s->length = 1000 + (int)( ( h >> 8 ) % 150000 );
	if ( strstr( name, "24bit" ) ) s->info.width = 3;
	if ( strstr( name, "nothing" ) ) s->length = 0;
	s->pos = 0;
	s->file = (int)h;
	return s;
}
void S_CodecCloseStream( snd_stream_t *s ) { free( s ); }
int S_CodecReadStream( snd_stream_t *s, int bytes, void *buffer ) {
	int n = s->length - s->pos, i;
	byte *b = buffer;
	if ( n > bytes ) n = bytes;
	if ( n < 0 ) n = 0;
	for ( i = 0; i < n; i++ ) b[i] = (byte)( ( ( s->pos + i ) * 2654435761u + (unsigned)s->file ) >> 13 );
	s->pos += n;
	return n;
}

/* ---- the device: the same for both, each with its own dma ---- */

static int cfg_samples, cfg_speed, cfg_fail;

static qboolean dma_init( dma_t *d ) {
	if ( cfg_fail ) return qfalse;
	d->channels = 2;
	d->samplebits = 16;
	d->samples = cfg_samples;
	d->submission_chunk = 1;
	d->speed = cfg_speed;
	d->buffer = calloc( cfg_samples, 2 );
	return qtrue;
}
static void dma_shutdown( dma_t *d ) { free( d->buffer ); d->buffer = NULL; }

qboolean ref_SNDDMA_Init( void ) { return dma_init( &ref_dma ); }
qboolean SNDDMA_Init( void ) { return dma_init( &dma ); }
qboolean ref_SNDDMAHD_DevList( void ) { Com_Printf( "devices\n" ); return qtrue; }
qboolean SNDDMAHD_DevList( void ) { Com_Printf( "devices\n" ); return qtrue; }
int ref_SNDDMA_GetDMAPos( void ) { return stub_dmapos; }
int SNDDMA_GetDMAPos( void ) { return stub_dmapos; }
void ref_SNDDMA_Shutdown( void ) { dma_shutdown( &ref_dma ); }
void SNDDMA_Shutdown( void ) { dma_shutdown( &dma ); }
void ref_SNDDMA_BeginPainting( void ) {}
void SNDDMA_BeginPainting( void ) {}
void ref_SNDDMA_Submit( void ) {}
void SNDDMA_Submit( void ) {}

/* ---- the scenario ---- */

typedef struct {
	unsigned ring;
	int painted, soundtime, rawend;
	unsigned channels, loops, sounds, prints, avi, err;
	int op;
} snd_digest_t;

static unsigned rng;
static unsigned rnd( void ) { return lcg( &rng ); }
static float frand( float lo, float hi ) { return lo + ( hi - lo ) * (float)( rnd() & 0xffff ) / 65535.0f; }

static int sfx_index( const side_t *s, const sfx_t *sfx ) { return sfx ? (int)( sfx - s->known ) : -1; }

static unsigned hash_channel( unsigned h, const side_t *s, const channel_t *ch ) {
	int sfx = sfx_index( s, ch->thesfx );
	HASH( h, sfx );
	if ( sfx >= 0 ) {	/* the C keeps its free list in a free channel's first 8 bytes */
		HASH( h, ch->allocTime );
		HASH( h, ch->startSample );
	}
	HASH( h, ch->entnum ); HASH( h, ch->entchannel ); HASH( h, ch->master_vol );
	HASH( h, ch->dopplerScale ); HASH( h, ch->oldDopplerScale ); HASH( h, ch->origin );
	HASH( h, ch->fixed_origin ); HASH( h, ch->doppler );
	HASH( h, ch->l ); HASH( h, ch->r ); HASH( h, ch->sodrot );
	return h;
}

/* each sound's data hashed once per load: (side, sfx) -> (data, length, hash) */
static const void *data_ptr[2][4096];
static int data_len[2][4096];
static unsigned data_hash[2][4096];

static unsigned hash_sounds( const side_t *s, qboolean data ) {
	unsigned h = 2166136261u;
	int i, side = (int)( s - sides );
	HASH( h, *s->numSfx );
	HASH( h, *s->allocated );
	for ( i = 0; i < *s->numSfx; i++ ) {
		const sfx_t *sfx = &s->known[i];
		int next = sfx_index( s, sfx->next );
		h = fnv( h, sfx->soundName, strlen( sfx->soundName ) );
		HASH( h, sfx->defaultSound ); HASH( h, sfx->inMemory ); HASH( h, sfx->soundCompressionMethod );
		HASH( h, sfx->soundLength ); HASH( h, sfx->lastTimeUsed ); HASH( h, sfx->weaponsound ); HASH( h, next );
		if ( data && sfx->soundData && sfx->soundLength > 0 ) {
			if ( data_ptr[side][i] != sfx->soundData || data_len[side][i] != sfx->soundLength ) {
				data_ptr[side][i] = sfx->soundData;
				data_len[side][i] = sfx->soundLength;
				data_hash[side][i] = fnv( 2166136261u, sfx->soundData, sfx->soundLength * 2 * sizeof( short ) );
			}
			HASH( h, data_hash[side][i] );
		}
	}
	return h;
}

static void digest( const side_t *s, snd_digest_t *d, int op, qboolean ring, qboolean data ) {
	int i;
	memset( d, 0, sizeof( *d ) );
	d->op = op;
	if ( ring && s->dma->buffer ) d->ring = fnv( 2166136261u, s->dma->buffer, s->dma->samples * s->dma->samplebits / 8 );
	d->painted = *s->painted;
	d->soundtime = *s->soundtime;
	d->rawend = *s->rawend;
	d->channels = 2166136261u;
	for ( i = 0; i < MAX_CHANNELS; i++ ) d->channels = hash_channel( d->channels, s, &s->channels[i] );
	d->loops = 2166136261u;
	HASH( d->loops, *s->numLoops );
	for ( i = 0; i < *s->numLoops; i++ ) d->loops = hash_channel( d->loops, s, &s->loops[i] );
	for ( i = 0; i < MAX_GENTITIES; i++ ) {
		const loopSound_t *l = &s->loopSounds[i];
		int sfx = sfx_index( s, l->sfx );
		HASH( d->loops, l->origin ); HASH( d->loops, l->velocity ); HASH( d->loops, sfx );
		HASH( d->loops, l->active ); HASH( d->loops, l->kill ); HASH( d->loops, l->doppler );
		HASH( d->loops, l->dopplerScale ); HASH( d->loops, l->oldDopplerScale ); HASH( d->loops, l->framenum );
	}
	d->sounds = hash_sounds( s, data );
	d->prints = print_hash;
	d->avi = avi_hash;
	d->err = err_hash;
}

static const char *sound_names[] = {
	"sound/weapons/m4/m4_fire.wav", "sound/weapons/de/de_fire.wav", "sound/weapons/he/explode.wav",
	"sound/player/step1.wav", "sound/player/step2.wav", "sound/player/pain.wav", "sound/misc/door.wav",
	"sound/misc/missing.wav", "sound/misc/empty.wav", "sound/misc/one.wav", "sound/misc/two.wav",
	"*falling1.wav", "sound/world/ambient1.wav", "sound/world/ambient2.wav", "sound/world/wind.wav",
	"sound/world/water", "sound/feedback/hit.wav", "sound/feedback/kill.wav", "sound/radio/a.b/c",
	"SOUND/Player/STEP1.WAV", "sound\\player\\step2.wav", "sound/weapons/sr8/sr8_fire.wav",
	"sound/a_very_long_sound_name_for_the_dmahd_suffix_to_be_added.wav",
};
#define NUM_NAMES ( sizeof( sound_names ) / sizeof( sound_names[0] ) )

static void random_axis( vec3_t axis[3] ) {
	double yaw = frand( -3.2f, 3.2f ), pitch = frand( -1.6f, 1.6f ), roll = frand( -0.5f, 0.5f );
	double sy = sin( yaw ), cy = cos( yaw ), sp = sin( pitch ), cp = cos( pitch ), sr = sin( roll ), cr = cos( roll );
	axis[0][0] = (float)( cp * cy ); axis[0][1] = (float)( cp * sy ); axis[0][2] = (float)( -sp );
	axis[1][0] = (float)( -sr * sp * cy + cr * sy ); axis[1][1] = (float)( -sr * sp * sy - cr * cy ); axis[1][2] = (float)( -sr * cp );
	axis[1][0] = -axis[1][0]; axis[1][1] = -axis[1][1]; axis[1][2] = -axis[1][2];
	axis[2][0] = (float)( cr * sp * cy + sr * sy ); axis[2][1] = (float)( cr * sp * sy - sr * cy ); axis[2][2] = (float)( cr * cp );
}

static void random_point( vec3_t p, const vec3_t near ) {
	switch ( rnd() % 4 ) {
	case 0: p[0] = near[0] + frand( -100, 100 ); p[1] = near[1] + frand( -100, 100 ); p[2] = near[2] + frand( -100, 100 ); break;
	case 1: p[0] = near[0] + frand( -1500, 1500 ); p[1] = near[1] + frand( -1500, 1500 ); p[2] = near[2] + frand( -300, 300 ); break;
	case 2: VectorCopy( near, p ); break;
	default: p[0] = frand( -8000, 8000 ); p[1] = frand( -8000, 8000 ); p[2] = frand( -2000, 2000 ); break;
	}
}

/* Runs the scenario for seed on a side; one digest per operation into
 * out (room for nops + 2), and returns how many. */
int snd_run( int side_num, unsigned seed, int nops, snd_digest_t *out ) {
	static const int speeds[] = { 22050, 44100, 11025, 48000 };
	static const int ring_sizes[] = { 16384, 32768, 8192, 65536 };
	static const char *mixers[] = { "10", "11", "20", "21", "30", "10", "7" };
	const side_t *s = &sides[side_num];
	/* static: what an operation changes before Com_Error longjmps out of it */
	static soundInterface_t si;
	static int handles[NUM_NAMES], numHandles, listener;
	static vec3_t listener_origin, axis[3];
	static byte raw[3000 * 4];
	int op, n = 0;

	/* sound memory is reused between scenarios: forget the hashed data */
	memset( data_ptr[side_num], 0, sizeof( data_ptr[side_num] ) );
	numHandles = 0;
	listener = 5;
	VectorClear( listener_origin );

	rng = seed;
	stub_time = 1000 + (int)( rnd() % 5000 );
	stub_dmapos = 0;
	stub_recording = 0;
	cls.framecount = 0;
	clc.aviSoundFrameRemainder = 0;
	print_hash = avi_hash = err_hash = 0;
	cfg_speed = speeds[rnd() % 4];
	cfg_samples = ring_sizes[rnd() % 4];
	cfg_fail = 0;
	Cvar_Set( "dmaHD_mixer", mixers[rnd() % 7] );
	set_cvarf( "dmaHD_interpolation", (float)( rnd() % 5 ) );
	set_cvarf( "dmaEX_StereoSeparation", frand( 0.0f, 2.5f ) );
	set_cvarf( "s_mixahead", ( rnd() % 4 == 0 ) ? frand( 0.0f, 0.004f ) : frand( 0.05f, 0.3f ) );
	set_cvarf( "s_mixPreStep", 0.05f );
	Cvar_Set( "s_show", "0" );
	s_volume = Cvar_Get( "s_volume", "0.8", 0 );
	set_cvarf( "s_volume", frand( 0.0f, 1.2f ) );
	s_musicVolume = Cvar_Get( "s_musicvolume", "0.25", 0 );
	set_cvarf( "s_musicvolume", frand( 0.0f, 1.0f ) );
	s_doppler = Cvar_Get( "s_doppler", "1", 0 );
	Cvar_Set( "s_doppler", ( rnd() & 3 ) ? "1" : "0" );
	cl_aviFrameRate = Cvar_Get( "cl_aviFrameRate", "25", 0 );
	set_cvarf( "cl_aviFrameRate", (float)( 10 + rnd() % 60 ) );
	random_axis( axis );

	memset( &si, 0, sizeof( si ) );
	op_jmp_set = 0;
	if ( !s->init( &si ) ) abort();
	si.BeginRegistration();
	digest( s, &out[n++], -1, qtrue, qtrue );

	for ( op = 0; op < nops; op++ ) {
		unsigned kind = rnd() % 32;
		qboolean ring = qfalse, data = qfalse;
		if ( getenv( "SND_VERBOSE" ) && atoi( getenv( "SND_VERBOSE" ) ) > 1 ) fprintf( stderr, "side %d op %d kind %u t=%d painted=%d sound=%d raw=%d\n", side_num, op, kind, stub_time, *s->painted, *s->soundtime, *s->rawend );
		vec3_t p, v;
		print_hash = avi_hash = err_hash = 0;
		op_jmp_set = 1;
		if ( setjmp( op_jmp ) ) {
			op_jmp_set = 0;
			digest( s, &out[n++], op, qtrue, qfalse );
			continue;
		}
		switch ( kind ) {
		case 0: case 1: case 2: case 3: case 4: case 5: case 6: case 7: case 8: {	/* time passes */
			/* now and then a hitch of 19-39 s, more than the ring holds */
			int dt = ( rnd() % 64 == 0 ) ? 19000 + (int)( rnd() % 20000 )
				: ( rnd() % 8 == 0 ) ? (int)( rnd() % 2000 ) : 1 + (int)( rnd() % 50 );
			int frames = (int)( (long long)dt * cfg_speed / 1000 );
			stub_time += dt;
			stub_dmapos = ( stub_dmapos + frames * 2 ) & ( cfg_samples - 1 );
			if ( rnd() & 1 ) cls.framecount++;
			si.Update();
			ring = qtrue;
			break;
		}
		case 9: case 10: {
			const char *name = sound_names[rnd() % NUM_NAMES];
			int h = si.RegisterSound( name, rnd() & 1 );
			if ( numHandles < (int)NUM_NAMES ) handles[numHandles++] = h;
			data = qtrue;
			break;
		}
		case 11: case 12: case 13: {	/* a sound starts */
			int ent = ( rnd() % 3 == 0 ) ? listener : (int)( rnd() % 64 );
			int h = ( numHandles && rnd() % 10 ) ? handles[rnd() % numHandles] : (int)( rnd() % 40 ) - 2;
			random_point( p, listener_origin );
			if ( rnd() % 4 == 0 ) {
				if ( rnd() % 20 == 0 ) ent = ( rnd() & 1 ) ? -1 : 1024;
				si.StartSound( NULL, ent, rnd() % 8, h );
			} else {
				si.StartSound( p, ent, rnd() % 8, h );
			}
			data = qtrue;
			break;
		}
		case 14:
			si.StartLocalSound( numHandles ? handles[rnd() % numHandles] : 0, rnd() % 8 );
			break;
		case 15: case 16: case 17: {	/* looping sounds */
			int ent = ( rnd() % 30 == 0 ) ? 1024 : (int)( rnd() % 64 );
			int h = numHandles ? handles[rnd() % numHandles] : 0;
			random_point( p, listener_origin );
			if ( rnd() & 1 ) VectorClear( v ); else { v[0] = frand( -400, 400 ); v[1] = frand( -400, 400 ); v[2] = frand( -100, 100 ); }
			if ( kind == 17 ) si.AddRealLoopingSound( ent, p, v, h ); else si.AddLoopingSound( ent, p, v, h );
			break;
		}
		case 18:
			si.StopLoopingSound( ( rnd() % 30 == 0 ) ? -1 : (int)( rnd() % 64 ) );
			break;
		case 19:
			si.ClearLoopingSounds( rnd() & 1 );
			break;
		case 20:
			random_point( p, listener_origin );
			si.UpdateEntityPosition( (int)( rnd() % 64 ), p );
			break;
		case 21: case 22: case 23: {	/* the listener moves */
			if ( rnd() % 8 == 0 ) listener = (int)( rnd() % 64 );
			listener_origin[0] += frand( -200, 200 ); listener_origin[1] += frand( -200, 200 ); listener_origin[2] += frand( -50, 50 );
			if ( rnd() & 1 ) random_axis( axis );
			si.Respatialize( listener, listener_origin, axis, rnd() % 10 == 0 );
			break;
		}
		case 24: {	/* raw samples (cinematics) */
			static const int rates[] = { 11025, 22050, 44100, 8000 };
			int count = (int)( rnd() % 3000 ), j;
			for ( j = 0; j < (int)sizeof( raw ); j++ ) raw[j] = (byte)rnd();
			si.RawSamples( count, rates[rnd() % 4], 1 + ( rnd() & 1 ), 1 + ( rnd() & 1 ), raw, frand( 0, 2 ) );
			break;
		}
		case 25: {
			static const char *music[] = { "music/a.ogg", "music/b.wav", "music/missing.ogg", "", NULL };
			si.StartBackgroundTrack( music[rnd() % 5], music[rnd() % 5] );
			break;
		}
		case 26:
			si.StopBackgroundTrack();
			break;
		case 27:
			switch ( rnd() % 4 ) {
			case 0: si.StopAllSounds(); break;
			case 1: si.ClearSoundBuffer(); break;
			case 2: si.DisableSounds(); break;
			default: si.BeginRegistration(); break;
			}
			ring = qtrue;
			break;
		case 28:
			switch ( rnd() % 5 ) {
			case 0: set_cvarf( "s_volume", frand( 0.0f, 1.5f ) ); break;
			case 1: set_cvarf( "s_musicvolume", frand( 0.0f, 1.0f ) ); break;
			case 2: Cvar_Set( "s_doppler", ( rnd() & 1 ) ? "1" : "0" ); break;
			case 3: Cvar_Set( "s_show", ( rnd() & 1 ) ? "1" : "0" ); break;
			default: stub_recording = !stub_recording; break;
			}
			break;
		case 29:
			switch ( rnd() % 3 ) {
			case 0: si.SoundInfo(); break;
			case 1: si.SoundList(); break;
			default: if ( devlist_cmd ) devlist_cmd(); break;
			}
			break;
		case 30:
			if ( rnd() % 4 == 0 ) {	/* snd_restart */
				si.Shutdown();
				cfg_speed = speeds[rnd() % 4];
				if ( !s->init( &si ) ) abort();
				si.BeginRegistration();
				ring = qtrue;
				data = qtrue;
			}
			break;
		default: {	/* a burst of sounds at once */
			int j, h = numHandles ? handles[rnd() % numHandles] : 0, ent = (int)( rnd() % 4 );
			qboolean same = rnd() & 1;	/* one sound again and again, 30 ms apart: past the 16 a sound may play */
			for ( j = 0; j < 40 && numHandles; j++ ) {
				random_point( p, listener_origin );
				if ( same ) {
					si.StartSound( p, ent, rnd() % 8, h );
					stub_time += 30 + (int)( rnd() % 3 );
				} else {
					si.StartSound( p, (int)( rnd() % 4 ), rnd() % 8, handles[rnd() % numHandles] );
					stub_time += (int)( rnd() % 3 );
				}
			}
			break;
		}
		}
		op_jmp_set = 0;
		digest( s, &out[n++], op, ring, data );
	}
	si.Shutdown();
	digest( s, &out[n++], nops, qfalse, qtrue );
	return n;
}

/* ---- for the tests of the Zig alone: a device and a clock to set ---- */

void snd_stage( int speed, int samples ) {
	cfg_fail = 0;
	cfg_speed = speed;
	cfg_samples = samples;
	stub_time = stub_dmapos = stub_recording = 0;
	op_jmp_set = 0;
	s_volume = Cvar_Get( "s_volume", "1", 0 );
	s_musicVolume = Cvar_Get( "s_musicvolume", "0", 0 );
	s_doppler = Cvar_Get( "s_doppler", "0", 0 );
	cl_aviFrameRate = Cvar_Get( "cl_aviFrameRate", "25", 0 );
	Cvar_Set( "s_volume", "1" );
	Cvar_Set( "s_mixahead", "0.2" );
	Cvar_Set( "s_mixPreStep", "0.05" );
	Cvar_Set( "dmaHD_mixer", "10" );
}
void snd_clock( int msec, int dmapos ) { stub_time = msec; stub_dmapos = dmapos; }
