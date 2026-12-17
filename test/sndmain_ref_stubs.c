/*
 * The engine around snd_main.c for src/sound/main_test.zig, and the
 * scenario both sides run: the C (side 0, test/sndmain_ref.c, its globals
 * renamed ref_*) and the Zig (side 1, src/sound/main.zig).
 *
 * The mixer behind them is a fake: S_Base_Init fails, or fills the
 * interface with functions that note their arguments (leaving one out,
 * now and then, which S_Init must find).  Cvars, commands and the codecs
 * are noted too.  After every operation the driver records a digest of
 * what was called, printed and raised.
 */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../code/client/client.h"
#include "../code/client/snd_local.h"

#define SIDE_DECL( p ) \
	void p##S_Init( void ); void p##S_Shutdown( void ); \
	void p##S_StartSound( vec3_t origin, int entnum, int entchannel, sfxHandle_t sfx ); \
	void p##S_StartLocalSound( sfxHandle_t sfx, int channelNum ); \
	void p##S_StartBackgroundTrack( const char *intro, const char *loop ); \
	void p##S_StopBackgroundTrack( void ); \
	void p##S_RawSamples( int samples, int rate, int width, int channels, const byte *data, float volume ); \
	void p##S_StopAllSounds( void ); \
	void p##S_ClearLoopingSounds( qboolean killall ); \
	void p##S_AddLoopingSound( int entityNum, const vec3_t origin, const vec3_t velocity, sfxHandle_t sfx ); \
	void p##S_AddRealLoopingSound( int entityNum, const vec3_t origin, const vec3_t velocity, sfxHandle_t sfx ); \
	void p##S_StopLoopingSound( int entityNum ); \
	void p##S_Respatialize( int entityNum, const vec3_t origin, vec3_t axis[3], int inwater ); \
	void p##S_UpdateEntityPosition( int entityNum, const vec3_t origin ); \
	void p##S_Update( void ); void p##S_DisableSounds( void ); void p##S_BeginRegistration( void ); \
	sfxHandle_t p##S_RegisterSound( const char *sample, qboolean compressed ); \
	void p##S_ClearSoundBuffer( void ); void p##S_SoundInfo( void ); void p##S_SoundList( void ); \
	extern cvar_t *p##s_volume, *p##s_musicVolume, *p##s_doppler, *p##s_backend;

SIDE_DECL( ref_ )
SIDE_DECL( )

typedef struct {
	void (*Init)( void );
	void (*Shutdown)( void );
	void (*StartSound)( vec3_t, int, int, sfxHandle_t );
	void (*StartLocalSound)( sfxHandle_t, int );
	void (*StartBackgroundTrack)( const char *, const char * );
	void (*StopBackgroundTrack)( void );
	void (*RawSamples)( int, int, int, int, const byte *, float );
	void (*StopAllSounds)( void );
	void (*ClearLoopingSounds)( qboolean );
	void (*AddLoopingSound)( int, const vec3_t, const vec3_t, sfxHandle_t );
	void (*AddRealLoopingSound)( int, const vec3_t, const vec3_t, sfxHandle_t );
	void (*StopLoopingSound)( int );
	void (*Respatialize)( int, const vec3_t, vec3_t[3], int );
	void (*UpdateEntityPosition)( int, const vec3_t );
	void (*Update)( void );
	void (*DisableSounds)( void );
	void (*BeginRegistration)( void );
	sfxHandle_t (*RegisterSound)( const char *, qboolean );
	void (*ClearSoundBuffer)( void );
	void (*SoundInfo)( void );
	void (*SoundList)( void );
	cvar_t **vars[4];
} side_t;

#define SIDE( p ) { p##S_Init, p##S_Shutdown, p##S_StartSound, p##S_StartLocalSound, p##S_StartBackgroundTrack, \
	p##S_StopBackgroundTrack, p##S_RawSamples, p##S_StopAllSounds, p##S_ClearLoopingSounds, p##S_AddLoopingSound, \
	p##S_AddRealLoopingSound, p##S_StopLoopingSound, p##S_Respatialize, p##S_UpdateEntityPosition, p##S_Update, \
	p##S_DisableSounds, p##S_BeginRegistration, p##S_RegisterSound, p##S_ClearSoundBuffer, p##S_SoundInfo, \
	p##S_SoundList, { &p##s_volume, &p##s_musicVolume, &p##s_doppler, &p##s_backend } }

static const side_t sides[2] = { SIDE( ref_ ), SIDE( ) };

/* ---- hashing ---- */

static unsigned fnv( unsigned h, const void *p, size_t n ) {
	const unsigned char *b = p;
	while ( n-- ) { h ^= *b++; h *= 16777619u; }
	return h;
}
#define HASH(h, v) ( (h) = fnv( (h), &(v), sizeof(v) ) )
static unsigned trace;
static void note( const char *what ) { trace = fnv( trace ^ 0x55, what, strlen( what ) ); }
static void note_vec( const float *v ) {
	if ( !v ) { note( "null" ); return; }
	trace = fnv( trace, v, 3 * sizeof( float ) );
}

static unsigned err_hash;
static jmp_buf on_error;

void QDECL Com_Printf( const char *fmt, ... ) {
	char buf[1024];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( buf, sizeof( buf ), fmt, ap );
	va_end( ap );
	note( buf );
}
void QDECL Com_Error( int code, const char *fmt, ... ) {
	char buf[1024];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( buf, sizeof( buf ), fmt, ap );
	va_end( ap );
	err_hash = fnv( err_hash ^ (unsigned)code, buf, strlen( buf ) );
	longjmp( on_error, 1 );
}

/* ---- cvars ---- */

#define MAX_VARS 16
static cvar_t vars[MAX_VARS];
static char var_names[MAX_VARS][32], var_strings[MAX_VARS][32];
static int num_vars;
static int cfg_initsound;

static cvar_t *find_var( const char *name ) {
	int i;
	for ( i = 0; i < num_vars; i++ ) if ( !strcmp( var_names[i], name ) ) return &vars[i];
	return NULL;
}
static void set_string( cvar_t *v, const char *value ) {
	int i = v - vars;
	Q_strncpyz( var_strings[i], value, sizeof( var_strings[i] ) );
	v->string = var_strings[i];
	v->value = atof( value );
	v->integer = atoi( value );
}
cvar_t *Cvar_Get( const char *name, const char *value, int flags ) {
	cvar_t *v = find_var( name );
	note( "Cvar_Get" ); note( name ); note( value ); HASH( trace, flags );
	if ( !v ) {
		if ( num_vars == MAX_VARS ) abort();
		v = &vars[num_vars];
		Q_strncpyz( var_names[num_vars], name, sizeof( var_names[0] ) );
		v->name = var_names[num_vars++];
		v->flags = flags;
		set_string( v, !strcmp( name, "s_initsound" ) ? ( cfg_initsound ? "1" : "0" ) : value );
	}
	return v;
}
void Cvar_Set( const char *name, const char *value ) {
	cvar_t *v = find_var( name );
	note( "Cvar_Set" ); note( name ); note( value );
	if ( v ) set_string( v, value );
}

/* ---- commands ---- */

#define MAX_CMDS 16
static struct { char name[32]; xcommand_t f; } cmds[MAX_CMDS];
static int argc;
static char argv[6][64];

void Cmd_AddCommand( const char *name, xcommand_t f ) {
	int i;
	note( "Cmd_AddCommand" ); note( name );
	for ( i = 0; i < MAX_CMDS; i++ ) if ( cmds[i].f && !strcmp( cmds[i].name, name ) ) { note( "again" ); return; }
	for ( i = 0; i < MAX_CMDS; i++ ) if ( !cmds[i].f ) {
		Q_strncpyz( cmds[i].name, name, sizeof( cmds[i].name ) );
		cmds[i].f = f;
		return;
	}
	abort();
}
void Cmd_RemoveCommand( const char *name ) {
	int i;
	note( "Cmd_RemoveCommand" ); note( name );
	for ( i = 0; i < MAX_CMDS; i++ ) if ( cmds[i].f && !strcmp( cmds[i].name, name ) ) cmds[i].f = NULL;
}
int Cmd_Argc( void ) { return argc; }
char *Cmd_Argv( int i ) { return i < argc ? argv[i] : ""; }

void S_CodecInit( void ) { note( "S_CodecInit" ); }
void S_CodecShutdown( void ) { note( "S_CodecShutdown" ); }

/* ---- the fake mixer ---- */

static void f_Shutdown( void ) { note( "Shutdown" ); }
static void f_StartSound( vec3_t origin, int entnum, int entchannel, sfxHandle_t sfx ) {
	note( "StartSound" ); note_vec( origin ); HASH( trace, entnum ); HASH( trace, entchannel ); HASH( trace, sfx );
}
static void f_StartLocalSound( sfxHandle_t sfx, int ch ) { note( "StartLocalSound" ); HASH( trace, sfx ); HASH( trace, ch ); }
static void f_StartBackgroundTrack( const char *intro, const char *loop ) {
	note( "StartBackgroundTrack" ); note( intro ? intro : "(null)" ); note( loop ? loop : "(null)" );
}
static void f_StopBackgroundTrack( void ) { note( "StopBackgroundTrack" ); }
static void f_RawSamples( int samples, int rate, int width, int channels, const byte *data, float volume ) {
	note( "RawSamples" ); HASH( trace, samples ); HASH( trace, rate ); HASH( trace, width ); HASH( trace, channels );
	HASH( trace, data ); HASH( trace, volume );
}
static void f_StopAllSounds( void ) { note( "StopAllSounds" ); }
static void f_ClearLoopingSounds( qboolean k ) { note( "ClearLoopingSounds" ); HASH( trace, k ); }
static void f_AddLoopingSound( int e, const vec3_t o, const vec3_t v, sfxHandle_t sfx ) {
	note( "AddLoopingSound" ); HASH( trace, e ); note_vec( o ); note_vec( v ); HASH( trace, sfx );
}
static void f_AddRealLoopingSound( int e, const vec3_t o, const vec3_t v, sfxHandle_t sfx ) {
	note( "AddRealLoopingSound" ); HASH( trace, e ); note_vec( o ); note_vec( v ); HASH( trace, sfx );
}
static void f_StopLoopingSound( int e ) { note( "StopLoopingSound" ); HASH( trace, e ); }
static void f_Respatialize( int e, const vec3_t o, vec3_t axis[3], int inwater ) {
	note( "Respatialize" ); HASH( trace, e ); note_vec( o );
	if ( axis ) { note_vec( axis[0] ); note_vec( axis[1] ); note_vec( axis[2] ); } else note( "null" );
	HASH( trace, inwater );
}
static void f_UpdateEntityPosition( int e, const vec3_t o ) { note( "UpdateEntityPosition" ); HASH( trace, e ); note_vec( o ); }
static void f_Update( void ) { note( "Update" ); }
static void f_DisableSounds( void ) { note( "DisableSounds" ); }
static void f_BeginRegistration( void ) { note( "BeginRegistration" ); }
static sfxHandle_t f_RegisterSound( const char *name, qboolean compressed ) {
	unsigned h = fnv( 2166136261u, name, strlen( name ) );
	note( "RegisterSound" ); note( name ); HASH( trace, compressed );
	return h % 4 ? (sfxHandle_t)( h % 1000 ) : 0;
}
static void f_ClearSoundBuffer( void ) { note( "ClearSoundBuffer" ); }
static void f_SoundInfo( void ) { note( "SoundInfo" ); }
static void f_SoundList( void ) { note( "SoundList" ); }

static int cfg_fail, cfg_hole;

qboolean S_Base_Init( soundInterface_t *si ) {
	note( "S_Base_Init" );
	if ( cfg_fail ) return qfalse;
	si->Shutdown = f_Shutdown;
	si->StartSound = f_StartSound;
	si->StartLocalSound = f_StartLocalSound;
	si->StartBackgroundTrack = f_StartBackgroundTrack;
	si->StopBackgroundTrack = f_StopBackgroundTrack;
	si->RawSamples = f_RawSamples;
	si->StopAllSounds = f_StopAllSounds;
	si->ClearLoopingSounds = f_ClearLoopingSounds;
	si->AddLoopingSound = f_AddLoopingSound;
	si->AddRealLoopingSound = f_AddRealLoopingSound;
	si->StopLoopingSound = f_StopLoopingSound;
	si->Respatialize = f_Respatialize;
	si->UpdateEntityPosition = f_UpdateEntityPosition;
	si->Update = f_Update;
	si->DisableSounds = f_DisableSounds;
	si->BeginRegistration = f_BeginRegistration;
	si->RegisterSound = f_RegisterSound;
	si->ClearSoundBuffer = f_ClearSoundBuffer;
	si->SoundInfo = f_SoundInfo;
	si->SoundList = f_SoundList;
	if ( cfg_hole ) ( (void **)si )[cfg_hole - 1] = NULL;
	return qtrue;
}

/* ---- the scenario ---- */

typedef struct { unsigned trace, err, vars; int op; } digest_t;

static unsigned rnd( unsigned *s ) { *s = *s * 1664525u + 1013904223u; return *s >> 8; }
static int pick( unsigned *s, int n ) { return (int)( rnd( s ) % (unsigned)n ); }

static void random_vec( unsigned *s, vec3_t v ) { v[0] = pick( s, 2000 ) - 1000; v[1] = pick( s, 2000 ) * 0.5f; v[2] = -(float)pick( s, 77 ); }

static const char *words[] = { "sound/a.wav", "music/b.ogg", "", "x", "sound/feet/step1", "music/loop.wav" };

static unsigned s;	/* (static: kept across a longjmp) */

int sndmain_run( int side, unsigned seed, int nops, digest_t *out ) {
	const side_t *sd = &sides[side];
	int op, k;
	s = seed;
	num_vars = 0;
	memset( vars, 0, sizeof( vars ) );
	memset( cmds, 0, sizeof( cmds ) );
	for ( op = 0; op < nops; op++ ) {
		digest_t *d = &out[op];
		vec3_t a, b, axis[3];
		int w = pick( &s, 30 );
		trace = err_hash = 0;
		memset( d, 0, sizeof( *d ) );
		d->op = op;
		random_vec( &s, a ); random_vec( &s, b );
		random_vec( &s, axis[0] ); random_vec( &s, axis[1] ); random_vec( &s, axis[2] );
		if ( !setjmp( on_error ) ) switch ( w ) {
		case 0: case 1:
			cfg_initsound = pick( &s, 5 ) != 0;
			cfg_fail = pick( &s, 6 ) == 0;
			cfg_hole = pick( &s, 8 ) == 0 ? 1 + pick( &s, 20 ) : 0;
			if ( num_vars && find_var( "s_initsound" ) ) set_string( find_var( "s_initsound" ), cfg_initsound ? "1" : "0" );
			sd->Init();
			break;
		case 2: sd->Shutdown(); break;
		case 3: sd->StartSound( pick( &s, 3 ) ? a : NULL, pick( &s, 1100 ), pick( &s, 8 ), pick( &s, 300 ) ); break;
		case 4: sd->StartLocalSound( pick( &s, 300 ), pick( &s, 8 ) ); break;
		case 5: sd->StartBackgroundTrack( words[pick( &s, 6 )], pick( &s, 3 ) ? words[pick( &s, 6 )] : NULL ); break;
		case 6: sd->StopBackgroundTrack(); break;
		case 7: sd->RawSamples( pick( &s, 5000 ), 22050, 1 + pick( &s, 2 ), 1 + pick( &s, 2 ), (const byte *)words, pick( &s, 100 ) * 0.01f ); break;
		case 8: sd->StopAllSounds(); break;
		case 9: sd->ClearLoopingSounds( pick( &s, 2 ) ); break;
		case 10: sd->AddLoopingSound( pick( &s, 1024 ), a, b, pick( &s, 300 ) ); break;
		case 11: sd->AddRealLoopingSound( pick( &s, 1024 ), a, b, pick( &s, 300 ) ); break;
		case 12: sd->StopLoopingSound( pick( &s, 1024 ) ); break;
		case 13: sd->Respatialize( pick( &s, 1024 ), a, axis, pick( &s, 2 ) ); break;
		case 14: sd->UpdateEntityPosition( pick( &s, 1024 ), a ); break;
		case 15: sd->Update(); break;
		case 16: sd->DisableSounds(); break;
		case 17: sd->BeginRegistration(); break;
		case 18: { sfxHandle_t h = sd->RegisterSound( words[pick( &s, 6 )], pick( &s, 2 ) ); HASH( trace, h ); break; }
		case 19: sd->ClearSoundBuffer(); break;
		case 20: sd->SoundInfo(); break;
		case 21: sd->SoundList(); break;
		default: {	/* a console command */
			static const char *names[] = { "play", "music", "s_list", "s_stop", "s_info", "play", "music" };
			const char *name = names[pick( &s, 7 )];
			argc = pick( &s, 5 );
			Q_strncpyz( argv[0], name, sizeof( argv[0] ) );
			for ( k = 1; k < argc; k++ ) Q_strncpyz( argv[k], words[pick( &s, 6 )], sizeof( argv[k] ) );
			for ( k = 0; k < MAX_CMDS; k++ ) if ( cmds[k].f && !strcmp( cmds[k].name, name ) ) { cmds[k].f(); break; }
			if ( k == MAX_CMDS ) note( "no such command" );
			break;
		}
		} else {
			/* a fatal error: start afresh */
			sd->Shutdown();
		}
		d->trace = trace;
		d->err = err_hash;
		for ( k = 0; k < 4; k++ ) {
			cvar_t *v = *sd->vars[k];
			int i = v ? (int)( v - vars ) : -1;
			HASH( d->vars, i );
		}
	}
	sd->Shutdown();
	return nops;
}
