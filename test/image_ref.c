/* Reference for the image loading test (src/image/image_test.zig): the C
   loaders that src/image replaced (test/image_ref_loaders.c, with
   code/qcommon/puff.c), run against a stand-in for the renderer's ri.

   ri.FS_ReadFile and ri.Malloc hand out memory followed by REF_SLACK zeroed
   bytes, so that a loader reading past the end of a file reads zeros (as
   the port does) and one writing past the end of its image does not
   corrupt the test.  ri.Error longjmps back to ref_load.  `long` is `int`
   while LoadBMP compiles, so it reads its header as 32-bit builds did. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../code/qcommon/q_shared.h"
#include "../code/qcommon/qfiles.h"
#include "../code/qcommon/puff.h"

/* Zeroed bytes after each file and allocation; ref_set_slack( 0 ) for
   timing the C as the engine ran it. */
static size_t REF_SLACK = 1 << 25;

void ref_set_slack( int bytes ) {
	REF_SLACK = ( size_t )bytes;
}

typedef struct {
	void	(*Printf)( int printLevel, const char *fmt, ... );
	void	(*Error)( int errorLevel, const char *fmt, ... );
	void	*(*Malloc)( int bytes );
	void	(*Free)( void *buf );
	int		(*FS_ReadFile)( const char *name, void **buf );
	void	(*FS_FreeFile)( void *buf );
} ref_ri_t;

static jmp_buf ref_jmp;
static const byte *ref_data;
static int ref_len;
static char ref_log[4096];
static int ref_log_levels; /* bit per level printed */

int LongSwap( int l ) {
	unsigned u = ( unsigned )l;
	return ( int )( ( u >> 24 ) | ( ( u >> 8 ) & 0xff00 ) | ( ( u << 8 ) & 0xff0000 ) | ( u << 24 ) );
}

static void ref_vlog( const char *fmt, va_list ap ) {
	size_t n = strlen( ref_log );
	vsnprintf( ref_log + n, sizeof( ref_log ) - n, fmt, ap );
}

static void ref_Printf( int level, const char *fmt, ... ) {
	va_list ap;
	ref_log_levels |= 1 << level;
	va_start( ap, fmt );
	ref_vlog( fmt, ap );
	va_end( ap );
}

static void ref_Error( int level, const char *fmt, ... ) {
	va_list ap;
	(void)level;
	ref_log[0] = 0;
	va_start( ap, fmt );
	ref_vlog( fmt, ap );
	va_end( ap );
	longjmp( ref_jmp, 1 );
}

/* What the loader holds, freed when ri.Error ends it (the C leaked it). */
static void *ref_held[16];

static void *ref_hold( void *p ) {
	int i;
	for ( i = 0; i < 16; i++ ) {
		if ( !ref_held[i] ) {
			ref_held[i] = p;
			break;
		}
	}
	return p;
}

static void *ref_Malloc( int bytes ) {
	return ref_hold( calloc( 1, ( size_t )( bytes < 0 ? 0 : bytes ) + REF_SLACK ) );
}

static void ref_Free( void *p ) {
	int i;
	for ( i = 0; i < 16; i++ ) {
		if ( ref_held[i] == p ) {
			ref_held[i] = NULL;
		}
	}
	free( p );
}

static int ref_ReadFile( const char *name, void **buf ) {
	byte *b;
	(void)name;
	b = calloc( 1, ( size_t )ref_len + REF_SLACK );
	memcpy( b, ref_data, ( size_t )ref_len );
	*buf = ref_hold( b );
	return ref_len;
}

static ref_ri_t ri = { ref_Printf, ref_Error, ref_Malloc, ref_Free, ref_ReadFile, ref_Free };

#define long int
#include "image_ref_loaders.c"
#undef long

/* Loads `data` as format 0 TGA, 1 BMP, 2 PCX (LoadPCX32), 3 PNG.  Returns
   1 with an image, 0 without (msg: what was printed, levels: which print
   levels), -1 for ri.Error (msg: its message). */
int ref_load( int format, const char *name, const byte *data, int len,
	byte **pic, int *w, int *h, const char **msg, int *levels ) {
	static void ( *const loaders[] )( const char *, byte **, int *, int * ) = { LoadTGA, LoadBMP, LoadPCX32, LoadPNG };
	byte *volatile p = NULL;

	ref_data = data;
	ref_len = len;
	ref_log[0] = 0;
	ref_log_levels = 0;
	*msg = ref_log;
	*w = *h = 0;
	*pic = NULL;
	memset( ref_held, 0, sizeof( ref_held ) );
	if ( setjmp( ref_jmp ) ) {
		int i;
		for ( i = 0; i < 16; i++ ) {
			free( ref_held[i] );
		}
		*levels = ref_log_levels;
		return -1;
	}
	loaders[format]( name, (byte **)&p, w, h );
	*levels = ref_log_levels;
	*pic = p;
	return p ? 1 : 0;
}

void ref_free( void *p ) {
	free( p );
}
