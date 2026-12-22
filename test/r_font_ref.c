/* The reference and the stubs of src/render/font_test.zig: the original
 * code/renderer/tr_font.c (what it exports renamed ref_*; its faults are
 * fixed there), and what it and src/render/font.zig need of the renderer. */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../code/renderer/tr_local.h"

#define RE_RegisterFont ref_RE_RegisterFont
#define R_InitFreeType ref_R_InitFreeType
#define R_DoneFreeType ref_R_DoneFreeType
#ifndef TR_FONT
#define TR_FONT "../code/renderer/tr_font.c"
#endif
#include TR_FONT
#undef RE_RegisterFont
#undef R_InitFreeType
#undef R_DoneFreeType

refimport_t ri;

static char log_buf[1 << 17];
static size_t log_len;
static void logf_( const char *fmt, ... ) {
	va_list ap;
	int n;
	va_start( ap, fmt );
	n = vsnprintf( log_buf + log_len, sizeof log_buf - log_len, fmt, ap );
	va_end( ap );
	if ( n > 0 && (size_t)n < sizeof log_buf - log_len ) {
		log_len += n;
	}
}
const char *f_log( void ) { return log_buf; }

static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char msg[4096];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "print %d %s", level, msg );
}
void QDECL Com_Error( int level, const char *fmt, ... ) {
	(void)level;
	fprintf( stderr, "unexpected Com_Error: %s\n", fmt );
	abort();
}
void QDECL Com_Printf( const char *fmt, ... ) { (void)fmt; }
void R_SyncRenderThread( void ) { logf_( "sync\n" ); }

/* a handle out of the name */
qhandle_t RE_RegisterShaderNoMip( const char *name ) {
	unsigned h = 2166136261u;
	const char *p;
	for ( p = name; *p; p++ ) {
		h = ( h ^ (byte)*p ) * 16777619u;
	}
	logf_( "%s\n", name );
	return h & 0x7fffffff;
}

/* ---- files: one for each size ---- */

#define MAX_FILES 16
static struct { char name[64]; byte *data; int len; } files[MAX_FILES];
static int num_files, files_out;

static int stub_FS_ReadFile( const char *name, void **buf ) {
	int i;
	logf_( "read %s %d\n", name, buf != NULL );
	for ( i = 0; i < num_files; i++ ) {
		if ( !strcmp( files[i].name, name ) ) {
			if ( buf ) {
				*buf = malloc( files[i].len + 1 );
				memcpy( *buf, files[i].data, files[i].len );
				( (byte *)*buf )[files[i].len] = 0;
				files_out++;
			}
			return files[i].len;
		}
	}
	if ( buf ) {
		*buf = NULL;
	}
	return -1;
}
static void stub_FS_FreeFile( void *buf ) {
	files_out--;
	free( buf );
}
int f_files_out( void ) { return files_out; }

void f_file( const char *name, const byte *data, int len ) {
	if ( num_files == MAX_FILES ) {
		abort();
	}
	snprintf( files[num_files].name, sizeof files[0].name, "%s", name );
	files[num_files].data = malloc( len + 1 );
	memcpy( files[num_files].data, data, len );
	files[num_files++].len = len;
}

void f_reset( void ) {
	while ( num_files ) {
		free( files[--num_files].data );
	}
	files_out = 0;
	log_len = 0;
	log_buf[0] = 0;
	ri.Printf = stub_Printf;
	ri.FS_ReadFile = stub_FS_ReadFile;
	ri.FS_FreeFile = stub_FS_FreeFile;
}
void f_clear_log( void ) { log_len = 0; log_buf[0] = 0; }
