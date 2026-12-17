/*
 * The engine around cl_cin.c for src/client/cinematic_test.zig, and the
 * scenario both sides run: the C (side 0, test/cin_ref.c, its globals
 * renamed ref_*) and the Zig (side 1, src/client/cinematic.zig, which
 * reaches the client through the CIN_Glue_* calls here, as it does
 * through code/client/cin_glue.c in the game).
 *
 * Each scenario has its own in-memory video/ files: the fixtures (made
 * with ffmpeg, plus CIN_CORPUS's), damaged copies of them (bytes flipped,
 * cut short, a chunk's size, id, flags or frame size changed), RoQ chunk
 * streams made up from scratch (codebooks, VQ frames and sound of random
 * bytes, PACKETs, HANG, JPEG and unknown chunks), an empty file, a short
 * one and one that isn't a RoQ.  The clock moves on at every
 * CL_ScaledMilliseconds.  After every operation the driver records a
 * digest of what was called, printed, drawn, uploaded and played, the
 * errors, what came back, the client state, s_rawend, the clock and the
 * files open.
 */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../code/client/client.h"

#define SIDE_DECL( p ) \
	void p##CIN_CloseAllVideos( void ); e_status p##CIN_StopCinematic( int handle ); \
	e_status p##CIN_RunCinematic( int handle ); \
	int p##CIN_PlayCinematic( const char *arg, int x, int y, int w, int h, int bits ); \
	void p##CIN_SetExtents( int handle, int x, int y, int w, int h ); \
	void p##CIN_SetLooping( int handle, qboolean loop ); void p##CIN_DrawCinematic( int handle ); \
	void p##CIN_UploadCinematic( int handle ); void p##CL_PlayCinematic_f( void ); \
	void p##SCR_DrawCinematic( void ); void p##SCR_RunCinematic( void ); void p##SCR_StopCinematic( void );

SIDE_DECL( ref_ )
SIDE_DECL( )

typedef struct {
	void (*CloseAllVideos)( void );
	e_status (*Stop)( int );
	e_status (*Run)( int );
	int (*Play)( const char *, int, int, int, int, int );
	void (*SetExtents)( int, int, int, int, int );
	void (*SetLooping)( int, qboolean );
	void (*Draw)( int );
	void (*Upload)( int );
	void (*PlayCinematic_f)( void );
	void (*ScrDraw)( void );
	void (*ScrRun)( void );
	void (*ScrStop)( void );
} side_t;

#define SIDE( p ) { p##CIN_CloseAllVideos, p##CIN_StopCinematic, p##CIN_RunCinematic, p##CIN_PlayCinematic, \
	p##CIN_SetExtents, p##CIN_SetLooping, p##CIN_DrawCinematic, p##CIN_UploadCinematic, p##CL_PlayCinematic_f, \
	p##SCR_DrawCinematic, p##SCR_RunCinematic, p##SCR_StopCinematic }

static const side_t sides[2] = { SIDE( ref_ ), SIDE( ) };

/* ---- hashing ---- */

static unsigned fnv( unsigned h, const void *p, size_t n ) {
	const unsigned char *b = p;
	while ( n-- ) { h ^= *b++; h *= 16777619u; }
	return h;
}
static unsigned hash_bytes( unsigned h, const unsigned char *p, size_t n ) {
	unsigned long long x = h ^ 0x9e3779b97f4a7c15ull;
	while ( n >= 8 ) {
		unsigned long long w;
		memcpy( &w, p, 8 );
		x = ( x ^ w ) * 0x100000001b3ull;
		x ^= x >> 29;
		p += 8; n -= 8;
	}
	while ( n-- ) x = ( x ^ *p++ ) * 0x100000001b3ull;
	return (unsigned)( x ^ ( x >> 32 ) );
}
#define HASH(h, v) ( (h) = fnv( (h), &(v), sizeof(v) ) )
static unsigned trace;
static int verbose;
static void note( const char *what ) {
	trace = fnv( trace ^ 0x55, what, strlen( what ) );
	if ( verbose > 1 ) fprintf( stderr, "    %s\n", what );
}
static void note_int( int v ) {
	HASH( trace, v );
	if ( verbose > 2 ) fprintf( stderr, "      %d\n", v );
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
void QDECL Com_DPrintf( const char *fmt, ... ) {
	char buf[1024];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( buf, sizeof( buf ), fmt, ap );
	va_end( ap );
	note( "D" );
	note( buf );
}
void QDECL Com_Error( int code, const char *fmt, ... ) {
	char buf[1024];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( buf, sizeof( buf ), fmt, ap );
	va_end( ap );
	if ( verbose ) fprintf( stderr, "    error %d: %s\n", code, buf );
	err_hash = fnv( err_hash ^ (unsigned)code, buf, strlen( buf ) );
	longjmp( on_error, 1 );
}

/* ---- the client and renderer ---- */

clientStatic_t cls;
refexport_t re;
glconfig_t glConfig;
vm_t *uivm;
static cvar_t timescale_var, ingamevideo_var;
cvar_t *com_timescale = &timescale_var;
cvar_t *cl_inGameVideo = &ingamevideo_var;
int s_rawend, s_soundtime, s_paintedtime;
static int clock_ms;
static unsigned clock_rng;
static char nextmap[64];

static unsigned rnd( unsigned *s ) { *s = *s * 1664525u + 1013904223u; return *s >> 8; }
static int pick( unsigned *s, int n ) { return (int)( rnd( s ) % (unsigned)n ); }

int CL_ScaledMilliseconds( void ) {
	clock_ms += 1 + pick( &clock_rng, 40 );
	return clock_ms;
}

intptr_t QDECL VM_Call( vm_t *vm, int callnum, ... ) {
	note( "VM_Call" ); note_int( callnum );
	return 0;
}
void Con_Close( void ) { note( "Con_Close" ); }
void SCR_AdjustFrom640( float *x, float *y, float *w, float *h ) {
	*x *= 1.6f; *y *= 1.5f; *w *= 1.6f; *h *= 1.5f;
}
char *Cvar_VariableString( const char *name ) {
	note( "Cvar_VariableString" ); note( name );
	return !strcmp( name, "nextmap" ) ? nextmap : "";
}
void Cvar_Set( const char *name, const char *value ) {
	note( "Cvar_Set" ); note( name ); note( value );
	if ( !strcmp( name, "nextmap" ) ) Q_strncpyz( nextmap, value, sizeof( nextmap ) );
}
void Cbuf_ExecuteText( int when, const char *text ) { note( "Cbuf_ExecuteText" ); note_int( when ); note( text ); }
void *Hunk_AllocateTempMemory( int size ) { return malloc( size ); }
void Hunk_FreeTempMemory( void *p ) { free( p ); }

static int argc;
static char argv[3][300];
char *Cmd_Argv( int i ) { return i < argc ? argv[i] : ""; }

/* the mixer's clock: S_RawSamples queues after s_rawend, S_Update plays */
void S_RawSamples( int samples, int rate, int width, int channels, const byte *data, float volume ) {
	note( "S_RawSamples" ); note_int( samples ); note_int( rate ); note_int( width ); note_int( channels );
	HASH( trace, volume );
	if ( samples > 0 ) trace = hash_bytes( trace, data, (size_t)samples * width * channels );
	if ( s_rawend < s_soundtime ) s_rawend = s_soundtime;
	s_rawend += samples;
}
void S_Update( void ) { note( "S_Update" ); s_soundtime += 100; }
void S_StopAllSounds( void ) { note( "S_StopAllSounds" ); }

static void f_DrawStretchRaw( int x, int y, int w, int h, int cols, int rows, const byte *data, int client, qboolean dirty ) {
	note( "DrawStretchRaw" ); note_int( x ); note_int( y ); note_int( w ); note_int( h );
	note_int( cols ); note_int( rows ); note_int( client ); note_int( dirty );
	if ( !dirty ) return;
	if ( cols < 0 || cols > 512 || rows < 0 || rows > 512 ) { note( "odd size" ); return; }
	trace = hash_bytes( trace, data, (size_t)cols * rows * 4 );
}
static void f_UploadCinematic( int w, int h, int cols, int rows, const byte *data, int client, qboolean dirty ) {
	note( "UploadCinematic" ); note_int( w ); note_int( h ); note_int( cols ); note_int( rows );
	note_int( client ); note_int( dirty );
	if ( dirty ) trace = hash_bytes( trace, data, 256 * 256 * 4 );
}

/* what code/client/cin_glue.c does in the game */
int CIN_Glue_ClsState( void ) { return cls.state; }
void CIN_Glue_SetClsState( int state ) { cls.state = state; }
int CIN_Glue_HwLimited( void ) { return glConfig.hardwareType == GLHW_RAGEPRO || glConfig.maxTextureSize <= 256; }
void CIN_Glue_CloseMenu( void ) { if ( uivm ) VM_Call( uivm, UI_SET_ACTIVE_MENU, UIMENU_NONE ); }
void CIN_Glue_DrawStretchRaw( int x, int y, int w, int h, int cols, int rows, const byte *data, int client, qboolean dirty ) {
	re.DrawStretchRaw( x, y, w, h, cols, rows, data, client, dirty );
}
void CIN_Glue_UploadCinematic( int w, int h, int cols, int rows, const byte *data, int client, qboolean dirty ) {
	re.UploadCinematic( w, h, cols, rows, data, client, dirty );
}

/* ---- the filesystem ---- */

typedef struct { char name[96]; unsigned char *data; int len; } vfile_t;

#define MAX_FIXTURES 64
static vfile_t fixtures[MAX_FIXTURES];
static int num_fixtures;

void cin_add_fixture( const char *name, const unsigned char *data, int len ) {
	vfile_t *f;
	if ( num_fixtures == MAX_FIXTURES ) return;
	f = &fixtures[num_fixtures++];
	Q_strncpyz( f->name, name, sizeof( f->name ) );
	f->data = malloc( len );
	memcpy( f->data, data, len );
	f->len = len;
}

#define MAX_FILES 16
static vfile_t files[MAX_FILES];
static int num_files;

#define MAX_HANDLES 64
static struct { int file, pos, open; } handles[MAX_HANDLES];

static int open_count( void ) {
	int i, n = 0;
	for ( i = 1; i < MAX_HANDLES; i++ ) n += handles[i].open;
	return n;
}

int FS_FOpenFileRead( const char *name, fileHandle_t *f, qboolean unique ) {
	int i, h;
	note( "FS_FOpenFileRead" ); note( name ); note_int( unique );
	for ( i = 0; i < num_files; i++ ) if ( !strcmp( files[i].name, name ) ) break;
	if ( i == num_files ) { if ( f ) *f = 0; return -1; }
	for ( h = 1; h < MAX_HANDLES; h++ ) if ( !handles[h].open ) break;
	if ( h == MAX_HANDLES ) { fprintf( stderr, "out of file handles\n" ); abort(); }
	handles[h].open = 1; handles[h].file = i; handles[h].pos = 0;
	*f = h;
	return files[i].len;
}
int FS_Read( void *buf, int len, fileHandle_t f ) {
	vfile_t *v;
	int n;
	note( "FS_Read" ); note_int( len ); note_int( f );
	if ( f <= 0 || f >= MAX_HANDLES || !handles[f].open ) { if ( f ) note( "read of a closed file" ); return 0; }
	v = &files[handles[f].file];
	n = v->len - handles[f].pos;
	if ( n > len ) n = len;
	if ( n < 0 ) n = 0;
	memcpy( buf, v->data + handles[f].pos, n );
	handles[f].pos += n;
	note_int( n );
	return n;
}
void FS_FCloseFile( fileHandle_t f ) {
	note( "FS_FCloseFile" ); note_int( f );
	if ( f > 0 && f < MAX_HANDLES && handles[f].open ) handles[f].open = 0;
	else if ( f ) note( "close of a closed file" );
}
void Sys_BeginStreamedFile( fileHandle_t f, int readahead ) { note( "Sys_BeginStreamedFile" ); note_int( f ); note_int( readahead ); }
void Sys_EndStreamedFile( fileHandle_t f ) { note( "Sys_EndStreamedFile" ); note_int( f ); }
int Sys_StreamedRead( void *buffer, int size, int count, fileHandle_t f ) { return FS_Read( buffer, size * count, f ); }

/* ---- making files ---- */

typedef struct { unsigned char *p; int len, cap; } bytes_t;

static void put( bytes_t *b, const void *data, int n ) {
	if ( b->len + n > b->cap ) {
		b->cap = ( b->len + n ) * 2 + 1024;
		b->p = realloc( b->p, b->cap );
	}
	if ( data ) memcpy( b->p + b->len, data, n ); else memset( b->p + b->len, 0, n );
	b->len += n;
}
static void put16( bytes_t *b, int v ) { unsigned char c[2] = { v & 255, ( v >> 8 ) & 255 }; put( b, c, 2 ); }
static void put32( bytes_t *b, unsigned v ) { put16( b, v & 0xffff ); put16( b, v >> 16 ); }
static void random_bytes( unsigned *s, bytes_t *b, int n ) {
	int i;
	put( b, NULL, n );
	for ( i = 0; i < n; i++ ) b->p[b->len - n + i] = (unsigned char)rnd( s );
}
static void chunk( unsigned *s, bytes_t *b, int id, int size, int flags ) {
	put16( b, id ); put32( b, size ); put16( b, flags );
	random_bytes( s, b, size );
}

static const int dims_good[] = { 16, 32, 48, 64, 128, 256, 512 };
static const int dims_any[] = { 0, 8, 16, 32, 48, 64, 240, 256, 264, 496, 512, 528, 1024, 65535 };
static const int ids[] = { 0x1000, 0x1001, 0x1002, 0x1011, 0x1012, 0x1013, 0x1020, 0x1021, 0x1030, 0x1084, 0x9999, 0 };

/* a VQ chunk's flags, its mean motion: often small, or a frame away */
static int vq_flags( unsigned *s ) {
	static const int moves[] = { 0, 1, -1, 2, -3, 5, -7, 8, 16, -16, 17, -15, 32, -32, 48, 64, -64, 127, -128 };
	if ( !pick( s, 3 ) ) return pick( s, 65536 );
	return ( moves[pick( s, 19 )] & 255 ) | ( moves[pick( s, 19 )] & 255 ) << 8;
}

static int vq_size( unsigned *s ) { return pick( s, 4 ) ? pick( s, 1 << ( 4 + pick( s, 13 ) ) ) : pick( s, 65537 ); }

/* a chunk of any kind, small enough for a PACKET when inner */
static void random_chunk( unsigned *s, bytes_t *b, int inner ) {
	int k = pick( s, 12 );
	int big = inner ? 3000 : 65537;
	switch ( k ) {
	case 0: case 1: {
		int flags = pick( s, 3 ) ? 0 : pick( s, 65536 );
		chunk( s, b, 0x1002, pick( s, 3 ) ? pick( s, 2600 ) : pick( s, big ), flags );
		break;
	}
	case 2: case 3: case 4:
		chunk( s, b, 0x1011, inner ? pick( s, 3000 ) : vq_size( s ), vq_flags( s ) );
		break;
	case 5: chunk( s, b, 0x1020, pick( s, 4 ) ? pick( s, 3000 ) : pick( s, big ), pick( s, 65536 ) ); break;
	case 6: chunk( s, b, 0x1021, pick( s, 4 ) ? pick( s, 3000 ) : pick( s, big ), pick( s, 65536 ) ); break;
	case 7: {
		put16( b, 0x1001 ); put32( b, 8 ); put16( b, 0 );
		put16( b, pick( s, 4 ) ? dims_good[pick( s, 7 )] : dims_any[pick( s, 14 )] );
		put16( b, pick( s, 4 ) ? dims_good[pick( s, 7 )] : dims_any[pick( s, 14 )] );
		put16( b, 8 ); put16( b, 4 );
		break;
	}
	case 8: chunk( s, b, ids[pick( s, 12 )], pick( s, 64 ), pick( s, 65536 ) ); break;
	case 9: chunk( s, b, 0x1013, pick( s, 32 ), 0 ); break;
	case 10:
		if ( !inner ) {	/* a PACKET of chunks */
			int n = 1 + pick( s, 4 ), i, at, flags;
			put16( b, 0x1030 );
			at = b->len;
			put32( b, 0 );
			flags = pick( s, 4 ) ? n : pick( s, 8 );
			put16( b, flags );
			for ( i = 0; i < n; i++ ) {
				int sub = b->len;
				random_chunk( s, b, 1 );
				if ( !pick( s, i ? 5 : 3 ) ) {	/* a size that runs past what is there, or to its end */
					int size = !i && pick( s, 2 ) ? 65536 - pick( s, 12 ) : pick( s, 2 ) ? 65536 - pick( s, 64 ) : pick( s, 65537 );
					b->p[sub + 2] = size & 255; b->p[sub + 3] = ( size >> 8 ) & 255; b->p[sub + 4] = ( size >> 16 ) & 255;
				}
			}
			if ( !pick( s, 4 ) ) random_bytes( s, b, 60000 + pick( s, 5000 ) );	/* a big packet */
			{
				int size = b->len - at - 6;
				if ( !pick( s, 6 ) ) size = pick( s, 70000 );
				b->p[at] = size & 255; b->p[at + 1] = ( size >> 8 ) & 255;
				b->p[at + 2] = ( size >> 16 ) & 255; b->p[at + 3] = 0;
			}
			break;
		}
		/* fall through */
	default:
		chunk( s, b, 0x1012, pick( s, 100 ), 0 );
		break;
	}
}

static void make_stream( unsigned *s, bytes_t *b ) {
	static const int fps[] = { 0, 30, 15, 60, 1 };
	int n = 4 + pick( s, 40 ), i;
	put16( b, 0x1084 ); put32( b, 0xffffffff ); put16( b, fps[pick( s, 5 )] );
	if ( !pick( s, 3 ) ) chunk( s, b, pick( s, 3 ) ? 0x1021 : 0x1020, pick( s, 4000 ), pick( s, 65536 ) );	/* sound first */
	if ( !pick( s, 4 ) ) chunk( s, b, 0x1011, vq_size( s ), vq_flags( s ) );	/* a frame before the frame size */
	if ( pick( s, 5 ) ) {
		put16( b, 0x1001 ); put32( b, 8 ); put16( b, 0 );
		put16( b, dims_good[pick( s, 7 )] ); put16( b, dims_good[pick( s, 7 )] ); put16( b, 8 ); put16( b, 4 );
	}
	for ( i = 0; i < n && b->len < 600000; i++ ) random_chunk( s, b, 0 );
}

/* the offsets of the chunk headers in a RoQ, as the decoder reads them */
static int chunks_of( const bytes_t *b, int *at, int max ) {
	int off = 8, n = 0;
	while ( off + 8 <= b->len && n < max ) {
		at[n++] = off;
		off += 8 + ( b->p[off + 2] | b->p[off + 3] << 8 | b->p[off + 4] << 16 );
	}
	return n;
}

static void damage( unsigned *s, bytes_t *b ) {
	static int at[8192];
	int k = pick( s, 6 ), i, n;
	switch ( k ) {
	case 0: break;
	case 1: {	/* flip bytes */
		int m = 1 + pick( s, 8 );
		n = chunks_of( b, at, 8192 );
		for ( i = 0; i < m && b->len; i++ ) {
			int pos = n && pick( s, 2 ) ? at[pick( s, n )] + pick( s, 8 ) : pick( s, b->len );
			if ( pos < b->len ) b->p[pos] ^= 1 << pick( s, 8 );
		}
		break;
	}
	case 2:	/* cut short */
		b->len = pick( s, 3 ) ? pick( s, b->len + 1 ) : pick( s, 24 );
		break;
	default: {	/* change chunks */
		int m = 1 + pick( s, 3 ), j;
		for ( j = 0; j < m; j++ ) {
			unsigned char *c;
			n = chunks_of( b, at, 8192 );
			if ( !n ) break;
			c = b->p + at[pick( s, n )];
			switch ( pick( s, 4 ) ) {
			case 0: {
				static const int sizes[] = { 0, 1, 7, 8, 65535, 65536, 65537, 0xffffff };
				int size = pick( s, 2 ) ? sizes[pick( s, 8 )] : ( c[2] | c[3] << 8 | c[4] << 16 ) + pick( s, 33 ) - 16;
				c[2] = size & 255; c[3] = ( size >> 8 ) & 255; c[4] = ( size >> 16 ) & 255;
				break;
			}
			case 1: { int id = ids[pick( s, 12 )]; c[0] = id & 255; c[1] = id >> 8; break; }
			case 2: c[6] = rnd( s ); c[7] = rnd( s ); break;
			default:
				if ( ( c[0] | c[1] << 8 ) == 0x1001 && c + 12 <= b->p + b->len ) {
					int w = dims_any[pick( s, 14 )], h = dims_any[pick( s, 14 )];
					c[8] = w & 255; c[9] = w >> 8; c[10] = h & 255; c[11] = h >> 8;
				} else {
					c[6] = rnd( s ); c[7] = rnd( s );
				}
				break;
			}
		}
		break;
	}
	}
}

static void add_file( const char *name, bytes_t *b ) {
	vfile_t *f = &files[num_files++];
	Q_strncpyz( f->name, name, sizeof( f->name ) );
	f->data = b->p;
	f->len = b->len;
	b->p = NULL; b->len = b->cap = 0;
}

static void make_files( unsigned *s ) {
	bytes_t b = { 0 };
	int i;
	for ( i = 0; i < num_files; i++ ) free( files[i].data );
	num_files = 0;
	for ( i = 0; i < 6; i++ ) {
		const vfile_t *f = &fixtures[pick( s, num_fixtures )];
		put( &b, f->data, f->len );
		if ( i ) damage( s, &b );
		add_file( va( "video/f%d.roq", i ), &b );
	}
	for ( i = 0; i < 3; i++ ) {
		make_stream( s, &b );
		if ( pick( s, 3 ) == 0 ) damage( s, &b );
		add_file( va( "video/s%d.roq", i ), &b );
	}
	{
		const vfile_t *f = &fixtures[pick( s, num_fixtures )];
		put( &b, f->data, f->len );
		add_file( "video/end.roq", &b );
	}
	add_file( "video/empty.roq", &b );
	put16( &b, 0x1084 ); put( &b, NULL, 1 );
	add_file( "video/tiny.roq", &b );
	random_bytes( s, &b, 100 );
	b.p[0] = 0x85;
	add_file( "video/bad.roq", &b );
}

/* ---- the scenario ---- */

typedef struct { unsigned trace, err; int ret, state, rawend, clock, open, op; } digest_t;

static const char *names[] = { "f0.roq", "f1.roq", "f2.roq", "f3.roq", "f4.roq", "f5.roq", "s0.roq", "s1.roq",
	"s2.roq", "end.roq", "empty.roq", "tiny.roq", "bad.roq", "nothere.roq", "video/f0.roq", "video/s1.roq",
	"video\\f1.roq", "VIDEO/F2.ROQ", "demoend.roq", "" };
#define NUM_NAMES ( sizeof( names ) / sizeof( names[0] ) )

static char long_name[5000];

static const char *random_name( unsigned *s ) {
	if ( !pick( s, 25 ) ) {
		int n = 200 + pick( s, 4500 ), i;
		for ( i = 0; i < n; i++ ) long_name[i] = 'a' + i % 26;
		long_name[n] = 0;
		if ( pick( s, 2 ) ) long_name[pick( s, n )] = '/';
		return long_name;
	}
	return names[pick( s, NUM_NAMES )];
}

static int extent( unsigned *s, int range ) {
	if ( !pick( s, 40 ) ) return pick( s, 2 ) ? 0x7fffff00 : -0x7fffff00;
	return pick( s, range ) - range / 8;
}

static const float timescales[] = { 1, 1, 1, 0.5f, 2, 1.5f, 0.25f };
static const int states[] = { CA_DISCONNECTED, CA_CINEMATIC, CA_ACTIVE, CA_CONNECTED, CA_CINEMATIC };

static unsigned s;	/* (static: kept across a longjmp) */
static int op, handles_seen[8], num_seen;

static int random_handle( unsigned *s ) {
	if ( num_seen && pick( s, 4 ) ) return handles_seen[pick( s, num_seen )];
	return pick( s, 20 ) - 2;
}
static void saw( int h ) {
	if ( h < 0 ) return;
	handles_seen[num_seen < 8 ? num_seen++ : pick( &s, 8 )] = h;
}

void cin_set_verbose( int v ) { verbose = v; }

void ref_cin_reset( void );
void cin_zig_reset( void );

int cin_run( int side, unsigned seed, int nops, digest_t *out ) {
	const side_t *sd = &sides[side];
	if ( side ) cin_zig_reset(); else ref_cin_reset();
	s = seed;
	clock_rng = seed ^ 0x5bd1e995;
	clock_ms = 1000 + pick( &s, 100000 );
	make_files( &s );
	memset( handles, 0, sizeof( handles ) );
	memset( &cls, 0, sizeof( cls ) );
	cls.state = CA_DISCONNECTED;
	re.DrawStretchRaw = f_DrawStretchRaw;
	re.UploadCinematic = f_UploadCinematic;
	glConfig.maxTextureSize = 2048;
	glConfig.hardwareType = GLHW_GENERIC;
	uivm = NULL;
	timescale_var.value = 1;
	ingamevideo_var.integer = 1;
	s_rawend = s_soundtime = 0;
	nextmap[0] = 0;
	num_seen = 0;
	for ( op = 0; op < nops; op++ ) {
		digest_t *d = &out[op];
		int w = pick( &s, 35 ), h;
		trace = err_hash = 0;
		memset( d, 0, sizeof( *d ) );
		d->op = op;
		if ( op == nops - 1 ) w = 15;
		if ( verbose > 1 ) fprintf( stderr, "  op %d: %d\n", op, w );
		if ( !setjmp( on_error ) ) switch ( w ) {
		case 0: case 1: case 2: case 3: {
			const char *name = random_name( &s );
			int x = extent( &s, 640 ), y = extent( &s, 480 ), ww = extent( &s, 640 ), hh = extent( &s, 480 );
			int bits = pick( &s, 32 ) & ~CIN_system;
			if ( !pick( &s, 4 ) ) bits |= CIN_system;
			d->ret = sd->Play( name, x, y, ww, hh, bits );
			saw( d->ret );
			break;
		}
		case 4: case 5: case 6: case 7: case 8: case 25: case 26: case 27: case 28:
			d->ret = sd->Run( random_handle( &s ) );
			break;
		case 9: case 10: case 29: sd->Draw( random_handle( &s ) ); break;
		case 11: case 30: sd->Upload( random_handle( &s ) ); break;
		case 12: d->ret = sd->Stop( random_handle( &s ) ); break;
		case 13:
			h = random_handle( &s );
			sd->SetExtents( h, extent( &s, 640 ), extent( &s, 480 ), extent( &s, 640 ), extent( &s, 480 ) );
			break;
		case 14: h = random_handle( &s ); sd->SetLooping( h, pick( &s, 3 ) ); break;
		case 15:
			if ( op == nops - 1 ) {
				/* close everything: stopping a system cinematic disconnects,
				   and a second one won't stop unless the state is back */
				int k;
				for ( k = 0; k < 16; k++ ) {
					cls.state = CA_CINEMATIC;
					sd->CloseAllVideos();
				}
			} else {
				sd->CloseAllVideos();
			}
			break;
		case 16: case 31: sd->ScrRun(); break;
		case 17: case 32: sd->ScrDraw(); break;
		case 18: sd->ScrStop(); break;
		case 19: {
			static const char *second[] = { "", "1", "2", "0", "12" };
			argc = 1 + pick( &s, 3 );
			Q_strncpyz( argv[0], "cinematic", sizeof( argv[0] ) );
			Q_strncpyz( argv[1], random_name( &s ), sizeof( argv[1] ) );
			Q_strncpyz( argv[2], second[pick( &s, 5 )], sizeof( argv[2] ) );
			sd->PlayCinematic_f();
			break;
		}
		case 20: cls.state = states[pick( &s, 5 )]; break;
		case 21:
			glConfig.maxTextureSize = pick( &s, 4 ) ? 2048 : 256;
			glConfig.hardwareType = pick( &s, 6 ) ? GLHW_GENERIC : GLHW_RAGEPRO;
			break;
		case 22:
			ingamevideo_var.integer = pick( &s, 3 ) != 0;
			timescale_var.value = timescales[pick( &s, 7 )];
			break;
		case 23: clock_ms += pick( &s, 3000 ); break;
		case 34: {	/* more videos than slots */
			int k, n = 10 + pick( &s, 10 );
			for ( k = 0; k < n; k++ ) {
				int bits = ( pick( &s, 32 ) & ~CIN_system ) | ( pick( &s, 2 ) ? CIN_system : 0 );
				d->ret = sd->Play( names[pick( &s, 10 )], 0, 0, 320, 240, bits );
				saw( d->ret );
			}
			break;
		}
		default:
			s_soundtime = pick( &s, 100000 );
			uivm = pick( &s, 2 ) ? (vm_t *)&uivm : NULL;
			Q_strncpyz( nextmap, pick( &s, 2 ) ? "map ut4_casa" : "", sizeof( nextmap ) );
			break;
		}
		d->trace = trace;
		d->err = err_hash;
		d->state = cls.state;
		d->rawend = s_rawend;
		d->clock = clock_ms;
		d->open = open_count();
	}
	return nops;
}
