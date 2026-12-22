/*
 * The reference and the stubs of src/render/skin_test.zig: the original
 * code/renderer/tr_skin.c (what it exports renamed ref_*) and what it and
 * src/render/skin.zig need of the renderer. s_side picks which of them runs.
 *
 * Every hunk allocation is followed by guard bytes, checked after each
 * call, so writing past one is seen. A file read is followed, after its
 * 0, by bytes that parse as one more surface, so reading past the end
 * shows as a surface the file does not have.
 */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../code/renderer/tr_local.h"

#define RE_RegisterSkin ref_RE_RegisterSkin
#define R_InitSkins ref_R_InitSkins
#define R_GetSkinByHandle ref_R_GetSkinByHandle
#define R_SkinList_f ref_R_SkinList_f
#include "../code/renderer/tr_skin.c"
#undef RE_RegisterSkin
#undef R_InitSkins
#undef R_GetSkinByHandle
#undef R_SkinList_f

static int ref;
void s_side( int is_ref ) { ref = is_ref; }

trGlobals_t tr;
refimport_t ri;

static char log_buf[1 << 16];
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

void QDECL Com_Error( int level, const char *fmt, ... ) {
	(void)level; (void)fmt;
	fprintf( stderr, "unexpected Com_Error\n" );
	abort();
}

void QDECL Com_Printf( const char *fmt, ... ) {
	char msg[4096];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "com %s", msg );
}

static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char msg[4096];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "print %d %s", level, msg );
}

void R_SyncRenderThread( void ) {
	logf_( "sync\n" );
}

/* ---- shaders: one per name ---------------------------------------------- */

#define MAX_STUB_SHADERS 4096
static shader_t *shaders[MAX_STUB_SHADERS];
static int num_shaders;
static shader_t default_shader;

shader_t *R_FindShader( const char *name, int lightmapIndex, qboolean mipRawImage ) {
	int i;
	logf_( "shader %s %d %d\n", name, lightmapIndex, mipRawImage );
	for ( i = 0; i < num_shaders; i++ ) {
		if ( !strcmp( shaders[i]->name, name ) ) {
			return shaders[i];
		}
	}
	if ( num_shaders == MAX_STUB_SHADERS ) {
		abort();
	}
	shaders[num_shaders] = calloc( 1, sizeof( shader_t ) );
	Q_strncpyz( shaders[num_shaders]->name, name, sizeof( shaders[num_shaders]->name ) );
	return shaders[num_shaders++];
}

/* ---- a hunk with guards ------------------------------------------------- */

#define GUARD 64
#define MAX_BLOCKS 100000
static byte *blocks[MAX_BLOCKS];
static int block_sizes[MAX_BLOCKS];
static int num_blocks;

static void *stub_Hunk_Alloc( int size, ha_pref pref ) {
	byte *p;
	logf_( "alloc %d %d\n", size, pref );
	if ( num_blocks == MAX_BLOCKS ) {
		abort();
	}
	p = calloc( 1, size + GUARD );
	memset( p + size, 0xa5, GUARD );
	blocks[num_blocks] = p;
	block_sizes[num_blocks++] = size;
	return p;
}

/* 1 if no allocation was written past. */
int s_guards_ok( void ) {
	int i, k;
	for ( i = 0; i < num_blocks; i++ ) {
		for ( k = 0; k < GUARD; k++ ) {
			if ( blocks[i][block_sizes[i] + k] != 0xa5 ) {
				return 0;
			}
		}
	}
	return 1;
}

/* ---- files -------------------------------------------------------------- */

#define MAX_FILES 1024
static char *file_names[MAX_FILES];
static char *file_data[MAX_FILES];
static int file_lens[MAX_FILES];
static int num_files, files_out;

/* What follows a file's 0: one more surface, if anything reads on. */
static const char past_end[] = "past_end,past_end_shader\n";

static int stub_FS_ReadFile( const char *name, void **buf ) {
	int i;
	for ( i = 0; i < num_files; i++ ) {
		if ( !Q_stricmp( file_names[i], name ) ) {
			char *b = malloc( file_lens[i] + 1 + sizeof past_end );
			memcpy( b, file_data[i], file_lens[i] );
			b[file_lens[i]] = 0;
			memcpy( b + file_lens[i] + 1, past_end, sizeof past_end );
			files_out++;
			logf_( "read %s\n", name );
			if ( buf ) {
				*buf = b;
			} else {
				free( b );
			}
			return file_lens[i];
		}
	}
	logf_( "read %s: not found\n", name );
	if ( buf ) {
		*buf = NULL;
	}
	return -1;
}

static void stub_FS_FreeFile( void *buf ) {
	files_out--;
	free( buf );
}

void s_file( const char *name, const char *data, int len ) {
	if ( num_files == MAX_FILES ) {
		abort();
	}
	file_names[num_files] = strdup( name );
	file_data[num_files] = malloc( len + 1 );
	memcpy( file_data[num_files], data, len );
	file_lens[num_files++] = len;
}

/* ---- the test's view ---------------------------------------------------- */

/* A fresh renderer: no files, no skins but the default one. */
void s_reset( void ) {
	int i;
	for ( i = 0; i < num_files; i++ ) {
		free( file_names[i] );
		free( file_data[i] );
	}
	num_files = 0;
	for ( i = 0; i < num_blocks; i++ ) {
		free( blocks[i] );
	}
	num_blocks = 0;
	for ( i = 0; i < num_shaders; i++ ) {
		free( shaders[i] );
	}
	num_shaders = 0;
	log_len = 0;
	log_buf[0] = 0;
	memset( &tr, 0, sizeof tr );
	strcpy( default_shader.name, "<default>" );
	tr.defaultShader = &default_shader;
	ri.Hunk_Alloc = stub_Hunk_Alloc;
	ri.FS_ReadFile = stub_FS_ReadFile;
	ri.FS_FreeFile = stub_FS_FreeFile;
	ri.Printf = stub_Printf;
	( ref ? ref_R_InitSkins : R_InitSkins )();
}

int s_register( const char *name ) {
	return ( ref ? ref_RE_RegisterSkin : RE_RegisterSkin )( name );
}

void s_list( void ) {
	( ref ? ref_R_SkinList_f : R_SkinList_f )();
}

int s_num_skins( void ) {
	return tr.numSkins;
}

int s_files_out( void ) {
	return files_out;
}

const char *s_log( void ) {
	return log_buf;
}

/* Skin h as text: its name, then a line per surface, "name shader". */
const char *s_dump( int h ) {
	static char out[1 << 16];
	skin_t *skin = ( ref ? ref_R_GetSkinByHandle : R_GetSkinByHandle )( h );
	size_t n;
	int j;
	n = snprintf( out, sizeof out, "%s %d\n", skin->name, skin->numSurfaces );
	for ( j = 0; j < skin->numSurfaces && j < MD3_MAX_SURFACES; j++ ) {
		n += snprintf( out + n, sizeof out - n, "%s %s\n", skin->surfaces[j]->name, skin->surfaces[j]->shader->name );
	}
	return out;
}
