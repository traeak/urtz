/* The reference and the stubs of src/render/image_test.zig: the original
 * code/renderer/tr_image.c (its symbols renamed ref_*), and what it and
 * src/render/image.zig need of the engine.  Both sides write what they do
 * (messages, files, calls below the seam with their pixels) to a log; each
 * has its own tr and cvars, swapped in by i_side.
 *
 * Temporary memory has to be freed in the opposite order, as in the hunk,
 * and nothing may write past an allocation. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "../code/renderer/tr_local.h"

void GLimp_SetGamma( unsigned char red[256], unsigned char green[256], unsigned char blue[256] );

#define R_GammaCorrect ref_R_GammaCorrect
#define R_TextureMode ref_R_TextureMode
#define R_SumOfUsedImages ref_R_SumOfUsedImages
#define R_ImageList_f ref_R_ImageList_f
#define R_LightScaleTexture ref_R_LightScaleTexture
#define R_CreateImage ref_R_CreateImage
#define R_LoadImage ref_R_LoadImage
#define R_FindImageFile ref_R_FindImageFile
#define R_InitFogTable ref_R_InitFogTable
#define R_FogFactor ref_R_FogFactor
#define R_CreateBuiltinImages ref_R_CreateBuiltinImages
#define R_SetColorMappings ref_R_SetColorMappings
#define R_InitImages ref_R_InitImages
#define R_DeleteTextures ref_R_DeleteTextures
#define SaveJPG ref_SaveJPG
#define SaveJPGToBuffer ref_SaveJPGToBuffer
#include "../code/renderer/tr_image.c"
#undef R_GammaCorrect
#undef R_TextureMode
#undef R_SumOfUsedImages
#undef R_ImageList_f
#undef R_CreateImage
#undef R_FindImageFile
#undef R_InitFogTable
#undef R_FogFactor
#undef R_SetColorMappings
#undef R_InitImages
#undef R_DeleteTextures
#undef SaveJPG
#undef SaveJPGToBuffer

trGlobals_t	tr;
glconfig_t	glConfig;
refimport_t	ri;
rhiApi_t	rhi;
qboolean	textureFilterAnisotropic;
int			maxAnisotropy;

/* ---- the log --------------------------------------------------------------- */

static char *log_buf;
static size_t log_len, log_cap;

static void logf_( const char *fmt, ... ) {
	va_list ap;
	int n;
	if ( log_cap - log_len < 70000 ) {
		log_cap = log_cap * 2 + 200000;
		log_buf = realloc( log_buf, log_cap );
	}
	va_start( ap, fmt );
	n = vsnprintf( log_buf + log_len, 65536, fmt, ap );
	va_end( ap );
	log_len += n < 65536 ? n : 65535;
}

static uint64_t hash_( const void *p, size_t n ) {
	const byte *b = p;
	uint64_t h = 14695981039346656037ull;
	while ( n-- ) {
		h = ( h ^ *b++ ) * 1099511628211ull;
	}
	return h;
}

/* ---- memory ---------------------------------------------------------------- */

#define GUARD 64
typedef struct block_s { struct block_s *next; int size; int kind; } block_t;
static block_t *hunk, *temp, *heap;	/* newest first */

static void *block_new( block_t **list, int size, int fill ) {
	block_t *b;
	byte *p;
	if ( size < 0 ) {
		logf_( "NEGATIVE SIZE %d\n", size );
		size = 0;
	}
	b = malloc( sizeof( *b ) + size + 2 * GUARD );
	b->size = size;
	b->next = *list;
	*list = b;
	p = (byte *)( b + 1 );
	memset( p, 0xa5, GUARD );
	memset( p + GUARD, fill, size );
	memset( p + GUARD + size, 0xa5, GUARD );
	return p + GUARD;
}

static void block_check( block_t *b ) {
	byte *p = (byte *)( b + 1 );
	int i;
	for ( i = 0; i < GUARD; i++ ) {
		if ( p[i] != 0xa5 || p[GUARD + b->size + i] != 0xa5 ) {
			logf_( "WRITE PAST AN ALLOCATION of %d\n", b->size );
			return;
		}
	}
}

static void block_free( block_t **list, void *data, int newest, const char *what ) {
	block_t **at = list, *b;
	while ( *at && (byte *)( *at + 1 ) + GUARD != (byte *)data ) {
		at = &( *at )->next;
	}
	b = *at;
	if ( !b || ( newest && at != list ) ) {
		logf_( "BAD FREE of %s\n", what );
		return;
	}
	block_check( b );
	*at = b->next;
	free( b );
}

static int block_clear( block_t **list ) {
	int n = 0;
	while ( *list ) {
		block_t *b = *list;
		block_check( b );
		*list = b->next;
		free( b );
		n++;
	}
	return n;
}

static void *stub_Hunk_Alloc( int size, ha_pref pref ) {
	logf_( "hunk %d %d\n", size, pref );
	return block_new( &hunk, size, 0 );
}
static void *stub_TempAlloc( int size ) {
	logf_( "temp %d\n", size );
	return block_new( &temp, size, 0xcd );
}
static void stub_TempFree( void *p ) { block_free( &temp, p, 1, "temporary memory" ); }
static void *stub_Malloc( int size ) { return block_new( &heap, size, 0xcd ); }
static void stub_Free( void *p ) { block_free( &heap, p, 0, "zone memory" ); }

/* ---- files ----------------------------------------------------------------- */

#define MAX_FILES 64
static struct { char name[128]; const byte *data; int len; } files[MAX_FILES];
static int num_files, files_out;

void i_files_clear( void ) { num_files = 0; }
void i_file( const char *name, const byte *data, int len ) {
	if ( num_files == MAX_FILES ) {
		abort();
	}
	snprintf( files[num_files].name, sizeof( files[0].name ), "%s", name );
	files[num_files].data = data;
	files[num_files++].len = len;
}

static int stub_FS_ReadFile( const char *name, void **buf ) {
	int i;
	logf_( "read %s\n", name );
	for ( i = 0; i < num_files; i++ ) {
		if ( !Q_stricmp( files[i].name, name ) ) {
			byte *p = malloc( files[i].len + 1 );
			memcpy( p, files[i].data, files[i].len );
			p[files[i].len] = 0;
			*buf = p;
			files_out++;
			return files[i].len;
		}
	}
	*buf = NULL;
	return -1;
}
static void stub_FS_FreeFile( void *buf ) { files_out--; free( buf ); }
static void stub_FS_WriteFile( const char *name, const void *data, int size ) {
	logf_( "write %s %d %016llx\n", name, size, (unsigned long long)hash_( data, size ) );
}

/* ---- messages -------------------------------------------------------------- */

static jmp_buf drop;

static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char text[8192];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( text, sizeof( text ), fmt, ap );
	va_end( ap );
	logf_( "print %d: %s", level, text );
}
static void QDECL stub_Error( int level, const char *fmt, ... ) {
	char text[8192];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( text, sizeof( text ), fmt, ap );
	va_end( ap );
	logf_( "error %d: %s\n", level, text );
	longjmp( drop, 1 );
}
/* q_shared.c's */
void QDECL Com_Error( int level, const char *fmt, ... ) {
	(void)level; (void)fmt;
	logf_( "Com_Error\n" );
	longjmp( drop, 1 );
}
void QDECL Com_Printf( const char *fmt, ... ) { (void)fmt; logf_( "Com_Printf\n" ); }

/* ---- below the seam -------------------------------------------------------- */

static void stub_ImageLevel( image_t *im, int level, int format, int w, int h, const byte *rgba ) {
	logf_( "level %u %d %x %dx%d %016llx\n", im->texnum, level, format, w, h, (unsigned long long)hash_( rgba, (size_t)w * h * 4 ) );
}
static void stub_ImageFilter( image_t *im, int lo, int hi, int aniso ) { logf_( "filter %u %x %x %d\n", im->texnum, lo, hi, aniso ); }
static void stub_ImageWrap( image_t *im, int mode ) { logf_( "wrap %u %x\n", im->texnum, mode ); }
static void stub_ImageSetFilter( image_t *im, int lo, int hi ) { logf_( "setfilter %u %x %x\n", im->texnum, lo, hi ); }
static void stub_DeleteAllImages( void ) { logf_( "delete all\n" ); }
void GLimp_SetGamma( unsigned char red[256], unsigned char green[256], unsigned char blue[256] ) {
	logf_( "ramps %016llx %016llx %016llx\n", (unsigned long long)hash_( red, 256 ), (unsigned long long)hash_( green, 256 ), (unsigned long long)hash_( blue, 256 ) );
}

/* ---- cvars and settings ---------------------------------------------------- */

cvar_t *r_picmip, *r_roundImagesDown, *r_colorMipLevels, *r_simpleMipMaps, *r_texturebits,
	*r_overBrightBits, *r_intensity, *r_gamma, *r_ext_max_anisotropy, *r_exactTextures;
static struct { const char *name; cvar_t **var; } names[] = {
	{ "r_picmip", &r_picmip }, { "r_roundImagesDown", &r_roundImagesDown }, { "r_colorMipLevels", &r_colorMipLevels },
	{ "r_simpleMipMaps", &r_simpleMipMaps }, { "r_texturebits", &r_texturebits }, { "r_overBrightBits", &r_overBrightBits },
	{ "r_intensity", &r_intensity }, { "r_gamma", &r_gamma }, { "r_ext_max_anisotropy", &r_ext_max_anisotropy },
	{ "r_exactTextures", &r_exactTextures },
};
#define NUM_CVARS ( (int)( sizeof( names ) / sizeof( names[0] ) ) )
static cvar_t cvars[NUM_CVARS], other_cvars[NUM_CVARS];
static trGlobals_t other_tr;
static int side;

static void stub_Cvar_Set( const char *name, const char *value ) {
	int i;
	logf_( "set %s %s\n", name, value );
	for ( i = 0; i < NUM_CVARS; i++ ) {
		if ( !strcmp( names[i].name, name ) ) {
			cvars[i].value = atof( value );
			cvars[i].integer = atoi( value );
		}
	}
}

void i_side( int s ) {
	if ( s != side ) {
		static trGlobals_t t;
		cvar_t v[NUM_CVARS];
		t = tr; tr = other_tr; other_tr = t;
		memcpy( v, cvars, sizeof( v ) );
		memcpy( cvars, other_cvars, sizeof( v ) );
		memcpy( other_cvars, v, sizeof( v ) );
		side = s;
	}
}

/* Both sides' cvars */
void i_cvar( int i, float value ) {
	cvars[i].value = other_cvars[i].value = value;
	cvars[i].integer = other_cvars[i].integer = value < 1e9f && value > -1e9f ? (int)value : 0;
}

void i_config( int max_size, int color_bits, int gamma, int s3tc, int voodoo, int aniso, int max_aniso ) {
	glConfig.maxTextureSize = max_size;
	glConfig.colorBits = color_bits;
	glConfig.deviceSupportsGamma = gamma;
	glConfig.textureCompression = s3tc ? TC_S3TC : TC_NONE;
	glConfig.hardwareType = voodoo ? GLHW_3DFX_2D3D : GLHW_GENERIC;
	textureFilterAnisotropic = aniso;
	maxAnisotropy = max_aniso;
}

/* Start again: no images, no memory, on both sides */
void i_reset( void ) {
	int i;
	block_clear( &temp );
	block_clear( &hunk );
	block_clear( &heap );
	memset( &tr, 0, sizeof( tr ) );
	memset( &other_tr, 0, sizeof( other_tr ) );
	for ( i = 0; i < NUM_CVARS; i++ ) {
		*names[i].var = &cvars[i];
	}
	ri.Printf = stub_Printf;
	ri.Error = stub_Error;
	ri.Hunk_Alloc = stub_Hunk_Alloc;
	ri.Hunk_AllocateTempMemory = stub_TempAlloc;
	ri.Hunk_FreeTempMemory = stub_TempFree;
	ri.Malloc = stub_Malloc;
	ri.Free = stub_Free;
	ri.Cvar_Set = stub_Cvar_Set;
	ri.FS_ReadFile = stub_FS_ReadFile;
	ri.FS_FreeFile = stub_FS_FreeFile;
	ri.FS_WriteFile = stub_FS_WriteFile;
	rhi.ImageLevel = stub_ImageLevel;
	rhi.ImageFilter = stub_ImageFilter;
	rhi.ImageWrap = stub_ImageWrap;
	rhi.ImageSetFilter = stub_ImageSetFilter;
	rhi.DeleteAllImages = stub_DeleteAllImages;
	memset( hashTable, 0, sizeof( hashTable ) );	/* tr_image.c's */
	R_DeleteTextures();		/* and the port's */
}

/* ---- calls ----------------------------------------------------------------- */

enum { OP_INIT, OP_CREATE, OP_FIND, OP_MODE, OP_SUM, OP_LIST, OP_COLORS, OP_DELETE, OP_GAMMA, OP_SAVE, OP_SAVEBUF, OP_FOGTABLE, OP_FOG };
#define CALL( f ) ( ref ? ref_##f : f )

static void log_image( const image_t *im ) {
	if ( !im ) {
		logf_( "no image\n" );
		return;
	}
	logf_( "image %s %dx%d %dx%d tex %u used %d format %x tmu %d mip %d picmip %d wrap %x next %s\n", im->imgName, im->width, im->height,
		im->uploadWidth, im->uploadHeight, im->texnum, im->frameUsed, im->internalFormat, im->TMU, im->mipmap, im->allowPicmip,
		im->wrapClampMode, im->next ? im->next->imgName : "-" );
}

/* Calls one side; i_log has what it did.  pic is copied, and the copy's
   contents afterwards are part of the log. */
void i_call( int ref, int op, const char *name, const byte *pic, int size, int a, int b, int c, int d, int e, const float *f ) {
	static byte *copy;
	int i, n;
	i_side( ref );
	log_len = 0;
	logf_( "" );
	free( copy );
	copy = malloc( size + 1 );
	if ( pic ) {
		memcpy( copy, pic, size );
	}
	if ( !setjmp( drop ) ) {
		switch ( op ) {
		case OP_INIT: CALL( R_InitImages )(); break;
		case OP_CREATE: log_image( CALL( R_CreateImage )( name, copy, a, b, c, d, e ) ); break;
		case OP_FIND: log_image( CALL( R_FindImageFile )( name, c, d, e ) ); break;
		case OP_MODE: CALL( R_TextureMode )( name ); break;
		case OP_SUM: logf_( "sum %d\n", CALL( R_SumOfUsedImages )() ); break;
		case OP_LIST: CALL( R_ImageList_f )(); break;
		case OP_COLORS: CALL( R_SetColorMappings )(); break;
		case OP_DELETE: CALL( R_DeleteTextures )(); break;
		case OP_GAMMA: CALL( R_GammaCorrect )( copy, size ); break;
		case OP_SAVE: CALL( SaveJPG )( (char *)name, c, a, b, copy ); break;
		case OP_SAVEBUF: {
			byte *out = malloc( a * b * 4 + 1 );
			n = CALL( SaveJPGToBuffer )( out, c, a, b, copy );
			logf_( "jpeg %d %016llx\n", n, (unsigned long long)hash_( out, n ) );
			free( out );
			break;
		}
		case OP_FOGTABLE: CALL( R_InitFogTable )(); break;
		case OP_FOG:
			for ( i = 0; i < a; i++ ) {
				float v = CALL( R_FogFactor )( f[i * 2], f[i * 2 + 1] );
				unsigned bits;
				memcpy( &bits, &v, 4 );
				logf_( "%08x ", bits );
			}
			break;
		}
	}
	if ( pic ) {
		logf_( "pic %016llx\n", (unsigned long long)hash_( copy, size ) );
	}
	logf_( "left: temp %d", block_clear( &temp ) );
	logf_( " zone %d files %d\n", block_clear( &heap ), files_out );
	files_out = 0;
	{
		block_t *blk;
		for ( blk = hunk; blk; blk = blk->next ) {
			block_check( blk );
			if ( op != OP_INIT ) {
				break;	/* the newest is enough */
			}
		}
	}
	logf_( "tr %d %d %08x %d %016llx", tr.numImages, tr.overbrightBits, *(unsigned *)&tr.identityLight, tr.identityLightByte,
		(unsigned long long)hash_( tr.fogTable, sizeof( tr.fogTable ) ) );
	if ( op == OP_INIT ) {
		log_image( tr.defaultImage ); log_image( tr.whiteImage ); log_image( tr.identityLightImage );
		log_image( tr.dlightImage ); log_image( tr.fogImage ); log_image( tr.scratchImage[0] ); log_image( tr.scratchImage[31] );
	}
}

const char *i_log( size_t *len ) { *len = log_len; return log_buf; }

/* This frame's number, and the last image drawn in it, on both sides */
void i_used( int frame ) {
	int s;
	for ( s = 0; s < 2; s++ ) {
		i_side( s );
		tr.frameCount = frame;
		if ( tr.numImages ) {
			tr.images[tr.numImages - 1]->frameUsed = frame;
		}
	}
}
int i_num_images( void ) { return tr.numImages; }
