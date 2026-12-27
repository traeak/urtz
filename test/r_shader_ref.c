/*
 * The renderer's shader system, two ways, for src/render/shader_test.zig:
 * the original code/renderer/tr_shader.c (its symbols renamed ref_*) and the
 * Zig port (src/render/shader.zig), sharing the tokenizer (q_shared.c) and stubs of the rest of the renderer.
 *
 * The stubs log what each side asks of the renderer (images, cinematics,
 * the sky, the render thread, messages) so the two logs can be compared;
 * s_dump() writes the shaders made (tr.shaders, sorted order, the special
 * shaders, the sun, the render command list) as text, pointers as indexes
 * or names.  s_call() runs one operation on either side, catching ri.Error.
 */
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define R_RemapShader ref_R_RemapShader
#define ParseSort ref_ParseSort
#define infoParms ref_infoParms
#define R_FindShaderByName ref_R_FindShaderByName
#define R_FindShader ref_R_FindShader
#define RE_RegisterShaderFromImage ref_RE_RegisterShaderFromImage
#define RE_RegisterShaderLightMap ref_RE_RegisterShaderLightMap
#define RE_RegisterShader ref_RE_RegisterShader
#define RE_RegisterShaderNoMip ref_RE_RegisterShaderNoMip
#define R_GetShaderByHandle ref_R_GetShaderByHandle
#define R_ShaderList_f ref_R_ShaderList_f
#define R_InitShaders ref_R_InitShaders
#include "../code/renderer/tr_local.h"
static void *qglActiveTextureARB;	/* tr_shader.c: is there multitexture? */
#include "../code/renderer/tr_shader.c"
#undef R_RemapShader
#undef ParseSort
#undef infoParms
#undef R_FindShaderByName
#undef R_FindShader
#undef RE_RegisterShaderFromImage
#undef RE_RegisterShaderLightMap
#undef RE_RegisterShader
#undef RE_RegisterShaderNoMip
#undef R_GetShaderByHandle
#undef R_ShaderList_f
#undef R_InitShaders

/* The Zig side. */
void R_RemapShader( const char *shaderName, const char *newShaderName, const char *timeOffset );
shader_t *R_FindShaderByName( const char *name );
shader_t *R_FindShader( const char *name, int lightmapIndex, qboolean mipRawImage );
qhandle_t RE_RegisterShaderFromImage( const char *name, int lightmapIndex, image_t *image, qboolean mipRawImage );
qhandle_t RE_RegisterShaderLightMap( const char *name, int lightmapIndex );
qhandle_t RE_RegisterShader( const char *name );
qhandle_t RE_RegisterShaderNoMip( const char *name );
shader_t *R_GetShaderByHandle( qhandle_t hShader );
void R_ShaderList_f( void );
void R_InitShaders( void );

/* ---- text out ------------------------------------------------------------ */

typedef struct {
	char *buf;
	size_t len, cap;
} text_t;

static void tprintf( text_t *t, const char *fmt, ... ) {
	va_list ap;
	int n;

	for ( ;; ) {
		size_t room = t->cap - t->len;
		va_start( ap, fmt );
		n = vsnprintf( t->buf ? t->buf + t->len : NULL, room, fmt, ap );
		va_end( ap );
		if ( n >= 0 && (size_t)n < room ) {
			t->len += n;
			return;
		}
		t->cap = t->cap * 2 + n + 4096;
		t->buf = realloc( t->buf, t->cap );
	}
}

static text_t log_text, dump_text;

#define logf_( ... ) tprintf( &log_text, __VA_ARGS__ )

/* ---- the engine and the renderer --------------------------------------- */

trGlobals_t tr;
glconfig_t glConfig;
refimport_t ri;
backEndData_t *backEndData[SMP_FRAMES];

static cvar_t cv_ignoreFastPath, cv_detailTextures, cv_vertexLight, cv_uiFullScreen, cv_smp, cv_printShaders;
cvar_t *r_ignoreFastPath = &cv_ignoreFastPath;
cvar_t *r_detailTextures = &cv_detailTextures;
cvar_t *r_vertexLight = &cv_vertexLight;
cvar_t *r_uiFullScreen = &cv_uiFullScreen;
cvar_t *r_smp = &cv_smp;
cvar_t *r_printShaders = &cv_printShaders;

/* Distinct bodies, so the linker cannot fold them into one address. */
static volatile int iterator_calls[4];
void RB_StageIteratorGeneric( void ) { iterator_calls[0]++; }
void RB_StageIteratorSky( void ) { iterator_calls[1] += 2; }
void RB_StageIteratorVertexLitTexture( void ) { iterator_calls[2] += 3; }
void RB_StageIteratorLightmappedMultitexture( void ) { iterator_calls[3] += 4; }

static const char *iterator_name( void ( *f )( void ) ) {
	if ( !f ) return "none";
	if ( f == RB_StageIteratorGeneric ) return "generic";
	if ( f == RB_StageIteratorSky ) return "sky";
	if ( f == RB_StageIteratorVertexLitTexture ) return "vlt";
	if ( f == RB_StageIteratorLightmappedMultitexture ) return "lmmt";
	return "?";
}

static jmp_buf s_jmp;
static int s_jmp_armed;
static char s_err[4096];

static void QDECL stub_Error( int level, const char *fmt, ... ) {
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( s_err, sizeof s_err, fmt, ap );
	va_end( ap );
	logf_( "error %d %s\n", level, s_err );
	if ( !s_jmp_armed ) {
		fprintf( stderr, "unexpected error: %s\n", s_err );
		abort();
	}
	longjmp( s_jmp, 1 );
}

void QDECL Com_Error( int level, const char *fmt, ... ) {
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( s_err, sizeof s_err, fmt, ap );
	va_end( ap );
	logf_( "com_error %d %s\n", level, s_err );
	if ( !s_jmp_armed ) {
		abort();
	}
	longjmp( s_jmp, 1 );
}

void QDECL Com_Printf( const char *fmt, ... ) {
	char msg[8192];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "com %s", msg );
}

static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char msg[8192];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "print %d %s", level, msg );
}

static int stub_argc = 1;
static int stub_Cmd_Argc( void ) {
	return stub_argc;
}

/* The hunk: zeroed, 32-byte aligned blocks, each followed by 16 bytes that
   change from block to block, so a read past one shows. */
static byte *hunk;
static size_t hunk_used, hunk_size = (size_t)1 << 28;
static unsigned hunk_blocks;

static void *stub_Hunk_Alloc( int size, ha_pref pref ) {
	byte *p;
	size_t n;
	int k;
	(void)pref;
	if ( !hunk ) {
		hunk = calloc( hunk_size, 1 );
	}
	if ( size < 0 ) {
		stub_Error( ERR_DROP, "Hunk_Alloc: negative size %d", size );
	}
	n = ( (size_t)size + 16 + 31 ) & ~(size_t)31;
	if ( hunk_used + n > hunk_size ) {
		stub_Error( ERR_DROP, "Hunk_Alloc failed on %i", size );
	}
	p = hunk + hunk_used;
	hunk_used += n;
	hunk_blocks++;
	for ( k = 0; k < 16; k++ ) {
		p[size + k] = (byte)( hunk_blocks * 131 + k * 7 + 1 );
	}
	return p;
}

/* The shader files: FS_ListFiles hands out a copy of the list, FS_ReadFile
   copies of the texts; both must come back. */
static int fs_count = -1;
static const char **fs_names;
static const char **fs_texts;
static const int *fs_lens;
static int files_out, lists_out;

static char **stub_FS_ListFiles( const char *path, const char *ext, int *n ) {
	char **list;
	int i;
	logf_( "list %s %s\n", path, ext );
	if ( fs_count < 0 ) {
		*n = 0;
		return NULL;
	}
	list = calloc( fs_count + 1, sizeof *list );
	for ( i = 0; i < fs_count; i++ ) {
		list[i] = strdup( fs_names[i] );
	}
	*n = fs_count;
	lists_out++;
	return list;
}

static void stub_FS_FreeFileList( char **list ) {
	int i;
	for ( i = 0; list[i]; i++ ) {
		free( list[i] );
	}
	free( list );
	lists_out--;
}

static int stub_FS_ReadFile( const char *name, void **buf ) {
	int i;
	logf_( "read %s\n", name );
	for ( i = 0; i < fs_count; i++ ) {
		char want[MAX_QPATH];
		snprintf( want, sizeof want, "scripts/%s", fs_names[i] );
		if ( !strcmp( want, name ) && fs_texts[i] ) {
			char *p = malloc( fs_lens[i] + 1 );
			memcpy( p, fs_texts[i], fs_lens[i] );
			p[fs_lens[i]] = 0;
			*buf = p;
			files_out++;
			return fs_lens[i];
		}
	}
	*buf = NULL;
	return -1;
}

/* The files that others hide, for the Zig side; the last must be NULL */
static const char *const *hidden_names, *const *hidden_texts;

static int stub_FS_ReadHidden( const char *name, int which, void **buf ) {
	int i;
	*buf = NULL;
	for ( i = 0; hidden_names[i]; i++ ) {
		char want[MAX_QPATH];
		snprintf( want, sizeof want, "scripts/%s", hidden_names[i] );
		if ( !strcmp( want, name ) && which-- == 0 ) {
			*buf = strdup( hidden_texts[i] );
			files_out++;
			return strlen( hidden_texts[i] );
		}
	}
	return -1;
}

void s_hidden( const char *const *names, const char *const *texts ) {
	hidden_names = names;
	hidden_texts = texts;
	ri.FS_ReadHidden = names ? stub_FS_ReadHidden : NULL;
}

static void stub_FS_FreeFile( void *buf ) {
	free( buf );
	files_out--;
}

static int stub_CIN_PlayCinematic( const char *name, int x, int y, int w, int h, int bits ) {
	unsigned hash = 0;
	const char *c;
	logf_( "cinematic %s %d %d %d %d %d\n", name, x, y, w, h, bits );
	if ( strstr( name, "missing" ) ) {
		return -1;
	}
	for ( c = name; *c; c++ ) {
		hash = hash * 31 + (byte)*c;
	}
	return hash % 16;
}

/* Images: interned by name; a name with "missing" in it is not found. */
#define MAX_STUB_IMAGES 65536
static image_t *images[MAX_STUB_IMAGES];
static int num_images;

static image_t *named_image( const char *name ) {
	int i;
	image_t *im;
	unsigned hash = 0;
	const char *c;
	for ( i = 0; i < num_images; i++ ) {
		if ( !strcmp( images[i]->imgName, name ) ) {
			return images[i];
		}
	}
	if ( num_images == MAX_STUB_IMAGES ) {
		abort();
	}
	im = calloc( 1, sizeof *im );
	Q_strncpyz( im->imgName, name, sizeof im->imgName );
	for ( c = name; *c; c++ ) {
		hash = hash * 31 + (byte)*c;
	}
	im->TMU = hash & 1;
	images[num_images++] = im;
	return im;
}

image_t *R_FindImageFile( const char *name, qboolean mipmap, qboolean allowPicmip, int glWrapClampMode ) {
	logf_( "image %s %d %d %d\n", name, mipmap, allowPicmip, glWrapClampMode );
	if ( strlen( name ) >= MAX_QPATH ) {
		return NULL;
	}
	if ( strstr( name, "missing" ) ) {
		return NULL;
	}
	return named_image( name );
}

void R_InitSkyTexCoords( float cloudLayerHeight ) {
	logf_( "skytc %a\n", cloudLayerHeight );
}

void R_SyncRenderThread( void ) {
	logf_( "sync\n" );
}

void R_DecomposeSort( unsigned sort, int *entityNum, shader_t **shader, int *fogNum, int *dlightMap ) {
	*fogNum = ( sort >> QSORT_FOGNUM_SHIFT ) & 31;
	*shader = tr.sortedShaders[ ( sort >> QSORT_SHADERNUM_SHIFT ) & (MAX_SHADERS-1) ];
	*entityNum = ( sort >> QSORT_ENTITYNUM_SHIFT ) & 1023;
	*dlightMap = sort & 3;
}

/* ---- settings and resets ----------------------------------------------- */

static int num_lightmaps;

void s_settings( int ignoreFastPath, int detailTextures, int vertexLight, int uiFullScreen, int smp,
		int printShaders, int voodoo, int permedia2, int textureEnvAdd, int multitexture, int lightmaps, int argc ) {
	cv_ignoreFastPath.integer = ignoreFastPath;
	cv_detailTextures.integer = detailTextures;
	cv_vertexLight.integer = vertexLight;
	cv_uiFullScreen.integer = uiFullScreen;
	cv_smp.integer = smp;
	cv_printShaders.integer = printShaders;
	glConfig.driverType = voodoo ? GLDRV_VOODOO : GLDRV_ICD;
	glConfig.hardwareType = permedia2 ? GLHW_PERMEDIA2 : GLHW_GENERIC;
	glConfig.textureEnvAddAvailable = textureEnvAdd;
	qglActiveTextureARB = multitexture ? &glConfig : NULL;
	glConfig.maxActiveTextures = multitexture ? 2 : 1;
	num_lightmaps = lightmaps;
	stub_argc = argc;
}

/* n names, with their texts (NULL: unreadable); n < 0: no list at all. */
void s_files( int n, const char **names, const char **texts, const int *lens ) {
	fs_count = n;
	fs_names = names;
	fs_texts = texts;
	fs_lens = lens;
}

/* The render command list: n draw surfaces with these sorts. */
static unsigned cmd_sorts[256];
static int num_cmd_sorts;

void s_commands( int n, const unsigned *sorts ) {
	num_cmd_sorts = n < 256 ? n : 256;
	memcpy( cmd_sorts, sorts, num_cmd_sorts * sizeof *sorts );
}

static void reset_commands( void ) {
	byte *c;
	setColorCommand_t *sc;
	drawSurfsCommand_t *ds;
	int i;

	if ( !backEndData[0] ) {
		backEndData[0] = calloc( 1, sizeof( backEndData_t ) );
	}
	c = backEndData[0]->commands.cmds;
	sc = (setColorCommand_t *)c;
	sc->commandId = RC_SET_COLOR;
	c += sizeof *sc;
	*(int *)c = RC_STRETCH_PIC;
	c += sizeof( stretchPicCommand_t );
	*(int *)c = RC_DRAW_BUFFER;
	c += sizeof( drawBufferCommand_t );
	*(int *)c = RC_SWAP_BUFFERS;
	c += sizeof( swapBuffersCommand_t );
	*(int *)c = RC_SCREENSHOT;
	c += sizeof( screenshotCommand_t );
	*(int *)c = RC_VIDEOFRAME;
	c += sizeof( videoFrameCommand_t );
	*(int *)c = RC_ARC;
	c += sizeof( arcCommand_t );
	*(int *)c = RC_GLOW;
	c += sizeof( glowCommand_t );
	*(int *)c = RC_ARROW;
	c += sizeof( arrowCommand_t );
	ds = (drawSurfsCommand_t *)c;
	memset( ds, 0, sizeof *ds );
	ds->commandId = RC_DRAW_SURFS;
	ds->drawSurfs = backEndData[0]->drawSurfs;
	ds->numDrawSurfs = num_cmd_sorts;
	for ( i = 0; i < num_cmd_sorts; i++ ) {
		backEndData[0]->drawSurfs[i].sort = cmd_sorts[i];
	}
	c += sizeof *ds;
	*(int *)c = RC_END_OF_LIST;
	tr.smpFrame = 0;
}

static image_t *special_images[3 + MAX_LIGHTMAPS + 32];

/* Before each run: an empty renderer and an empty shader system on both
   sides (tr_shader.c's statics are this file's). */
void s_reset( void ) {
	int i;
	char name[64];

	ri.Error = stub_Error;
	ri.Printf = stub_Printf;
	ri.Hunk_Alloc = stub_Hunk_Alloc;
	ri.Cmd_Argc = stub_Cmd_Argc;
	ri.FS_ListFiles = stub_FS_ListFiles;
	ri.FS_FreeFileList = stub_FS_FreeFileList;
	ri.FS_ReadFile = stub_FS_ReadFile;
	ri.FS_FreeFile = stub_FS_FreeFile;
	ri.CIN_PlayCinematic = stub_CIN_PlayCinematic;

	if ( hunk ) {
		memset( hunk, 0, hunk_used );
	}
	hunk_used = 0;
	hunk_blocks = 0;

	memset( &tr, 0, sizeof tr );
	if ( !special_images[0] ) {
		special_images[0] = named_image( "*white" );
		special_images[1] = named_image( "*default" );
		for ( i = 0; i < MAX_LIGHTMAPS; i++ ) {
			snprintf( name, sizeof name, "*lightmap%d", i );
			special_images[2 + i] = named_image( name );
		}
		for ( i = 0; i < 32; i++ ) {
			snprintf( name, sizeof name, "*scratch%d", i );
			special_images[2 + MAX_LIGHTMAPS + i] = named_image( name );
		}
	}
	tr.whiteImage = special_images[0];
	tr.defaultImage = special_images[1];
	for ( i = 0; i < MAX_LIGHTMAPS; i++ ) {
		tr.lightmaps[i] = special_images[2 + i];
	}
	for ( i = 0; i < 32; i++ ) {
		tr.scratchImage[i] = special_images[2 + MAX_LIGHTMAPS + i];
	}
	tr.numLightmaps = num_lightmaps;
	tr.sunLight[0] = 1;
	tr.sunDirection[2] = 1;
	reset_commands();

	/* tr_shader.c's state */
	memset( &shader, 0, sizeof shader );
	memset( stages, 0, sizeof stages );
	memset( texMods, 0, sizeof texMods );
	memset( hashTable, 0, sizeof hashTable );
	memset( shaderTextHashTable, 0, sizeof shaderTextHashTable );
	s_shaderText = NULL;

	log_text.len = 0;
	if ( log_text.buf ) log_text.buf[0] = 0;
	files_out = 0;
	lists_out = 0;
}

const char *s_log( void ) {
	logf_( "%s", "" );
	return log_text.buf;
}

int s_files_out( void ) {
	return files_out;
}

int s_lists_out( void ) {
	return lists_out;
}

const char *s_error( void ) {
	return s_err;
}

/* ---- running one operation ---------------------------------------------- */

enum {
	OP_INIT, OP_FIND, OP_BY_NAME, OP_REGISTER, OP_REGISTER_NOMIP, OP_REGISTER_LIGHTMAP,
	OP_FROM_IMAGE, OP_REMAP, OP_BY_HANDLE, OP_LIST
};

static int index_of( const shader_t *sh ) {
	return sh ? sh->index : -1;
}

/* Fills the stack below with a pattern, so that tr_shader.c reading a
   variable it never set reads the same, non-zero, every time. */
static void __attribute__((noinline)) poison_stack( void ) {
	volatile byte junk[65536];
	int k;
	for ( k = 0; k < (int)sizeof junk; k++ ) {
		junk[k] = (byte)( 0xa5 ^ k );
	}
}

/* Runs op on the reference (ref) or the port; returns what it returned
   (a shader as its index), or -999999 if it dropped (ri.Error). */
int s_call( int ref, int op, const char *a, const char *b, const char *c, int i, int j ) {
	volatile int ret = 0;

	logf_( "op %d %s %s %s %d %d\n", op, a ? a : "-", b ? b : "-", c ? c : "-", i, j );
	poison_stack();
	s_jmp_armed = 1;
	if ( setjmp( s_jmp ) ) {
		s_jmp_armed = 0;
		logf_( "-> dropped\n" );
		return -999999;
	}
	switch ( op ) {
	case OP_INIT:
		if ( ref ) ref_R_InitShaders(); else R_InitShaders();
		break;
	case OP_FIND:
		ret = index_of( ref ? ref_R_FindShader( a, i, j ) : R_FindShader( a, i, j ) );
		break;
	case OP_BY_NAME:
		ret = index_of( ref ? ref_R_FindShaderByName( a ) : R_FindShaderByName( a ) );
		break;
	case OP_REGISTER:
		ret = ref ? ref_RE_RegisterShader( a ) : RE_RegisterShader( a );
		break;
	case OP_REGISTER_NOMIP:
		ret = ref ? ref_RE_RegisterShaderNoMip( a ) : RE_RegisterShaderNoMip( a );
		break;
	case OP_REGISTER_LIGHTMAP:
		ret = ref ? ref_RE_RegisterShaderLightMap( a, i ) : RE_RegisterShaderLightMap( a, i );
		break;
	case OP_FROM_IMAGE: {
		image_t *im = b ? named_image( b ) : NULL;
		ret = ref ? ref_RE_RegisterShaderFromImage( a, i, im, j ) : RE_RegisterShaderFromImage( a, i, im, j );
		break;
	}
	case OP_REMAP:
		if ( ref ) ref_R_RemapShader( a, b, c ); else R_RemapShader( a, b, c );
		break;
	case OP_BY_HANDLE:
		ret = index_of( ref ? ref_R_GetShaderByHandle( i ) : R_GetShaderByHandle( i ) );
		break;
	case OP_LIST:
		stub_argc = i;
		if ( ref ) ref_R_ShaderList_f(); else R_ShaderList_f();
		break;
	}
	s_jmp_armed = 0;
	logf_( "-> %d\n", ret );
	return ret;
}

/* ---- the dump ----------------------------------------------------------- */

#define D( ... ) tprintf( &dump_text, __VA_ARGS__ )

static unsigned fbits( float f ) {
	unsigned u;
	memcpy( &u, &f, 4 );
	return u;
}

static const char *image_name( const image_t *im ) {
	return im ? im->imgName : "-";
}

static void dump_wave( const char *what, const waveForm_t *w ) {
	D( " %s(%d %08x %08x %08x %08x)", what, w->func, fbits( w->base ), fbits( w->amplitude ), fbits( w->phase ), fbits( w->frequency ) );
}

static void dump_bundle( const textureBundle_t *b ) {
	int k;
	D( "   bundle" );
	for ( k = 0; k < MAX_IMAGE_ANIMATIONS; k++ ) {
		D( " %s", image_name( b->image[k] ) );
	}
	D( " anims %d %08x tcgen %d", b->numImageAnimations, fbits( b->imageAnimationSpeed ), b->tcGen );
	for ( k = 0; k < 6; k++ ) {
		D( " %08x", fbits( b->tcGenVectors[k / 3][k % 3] ) );
	}
	D( " video %d %d lm %d %d texmods %d\n", b->videoMapHandle, b->isVideoMap, b->isLightmap, b->vertexLightmap, b->numTexMods );
	if ( b->numTexMods && !b->texMods ) {
		D( "    texmods NULL\n" );
		return;
	}
	for ( k = 0; k < b->numTexMods && k < 64; k++ ) {
		const texModInfo_t *t = &b->texMods[k];
		D( "    texmod %d", t->type );
		dump_wave( "wave", &t->wave );
		D( " %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x %08x\n",
			fbits( t->matrix[0][0] ), fbits( t->matrix[0][1] ), fbits( t->matrix[1][0] ), fbits( t->matrix[1][1] ),
			fbits( t->translate[0] ), fbits( t->translate[1] ), fbits( t->scale[0] ), fbits( t->scale[1] ),
			fbits( t->scroll[0] ), fbits( t->scroll[1] ), fbits( t->rotateSpeed ) );
	}
}

static void dump_shader( const shader_t *sh ) {
	int k;

	D( "shader %d %s lm %d asked %d sorted %d sort %08x default %d explicit %d surf %08x contents %08x merge %d sky %d\n",
		sh->index, sh->name, sh->lightmapIndex, sh->askedLightmap, sh->sortedIndex, fbits( sh->sort ), sh->defaultShader,
		sh->explicitlyDefined, sh->surfaceFlags, sh->contentFlags, sh->entityMergable, sh->isSky );
	D( " sky %08x", fbits( sh->sky.cloudHeight ) );
	for ( k = 0; k < 6; k++ ) {
		D( " %s/%s", image_name( sh->sky.outerbox[k] ), image_name( sh->sky.innerbox[k] ) );
	}
	D( "\n fog %08x %08x %08x %08x portal %08x mt %d cull %d offset %d nomip %d nopicmip %d fogpass %d needs %d%d%d%d\n",
		fbits( sh->fogParms.color[0] ), fbits( sh->fogParms.color[1] ), fbits( sh->fogParms.color[2] ),
		fbits( sh->fogParms.depthForOpaque ), fbits( sh->portalRange ), sh->multitextureEnv, sh->cullType,
		sh->polygonOffset, sh->noMipMaps, sh->noPicMip, sh->fogPass, sh->needsNormal, sh->needsST1, sh->needsST2, sh->needsColor );
	D( " deforms %d", sh->numDeforms );
	for ( k = 0; k < MAX_SHADER_DEFORMS; k++ ) {
		const deformStage_t *d = &sh->deforms[k];
		D( " [%d %08x %08x %08x", d->deformation, fbits( d->moveVector[0] ), fbits( d->moveVector[1] ), fbits( d->moveVector[2] ) );
		dump_wave( "w", &d->deformationWave );
		D( " %08x %08x %08x %08x]", fbits( d->deformationSpread ), fbits( d->bulgeWidth ), fbits( d->bulgeHeight ), fbits( d->bulgeSpeed ) );
	}
	D( "\n passes %d iterator %s clamp %08x offset %08x states %d %d %d %d %ld remap %d next %d\n",
		sh->numUnfoggedPasses, iterator_name( sh->optimalStageIteratorFunc ), fbits( sh->clampTime ), fbits( sh->timeOffset ),
		sh->numStates, index_of( sh->currentShader ), index_of( sh->parentShader ), sh->currentState, (long)sh->expireTime,
		index_of( sh->remappedShader ), index_of( sh->next ) );
	for ( k = 0; k < MAX_STATES_PER_SHADER; k++ ) {
		if ( sh->shaderStates[k] ) {
			D( " state %d %d\n", k, sh->shaderStates[k] );
		}
	}
	for ( k = 0; k < MAX_SHADER_STAGES; k++ ) {
		const shaderStage_t *s = sh->stages[k];
		if ( !s ) {
			D( "  stage %d -\n", k );
			continue;
		}
		D( "  stage %d active %d", k, s->active );
		dump_wave( "rgb", &s->rgbWave );
		D( " %d", s->rgbGen );
		dump_wave( "alpha", &s->alphaWave );
		D( " %d const %d %d %d %d bits %08x fog %d detail %d\n", s->alphaGen, s->constantColor[0], s->constantColor[1],
			s->constantColor[2], s->constantColor[3], s->stateBits, s->adjustColorsForFog, s->isDetail );
		dump_bundle( &s->bundle[0] );
		dump_bundle( &s->bundle[1] );
	}
}

/* The shaders made, in text (valid until the next dump). */
const char *s_dump( void ) {
	int i;

	dump_text.len = 0;
	D( "shaders %d\n", tr.numShaders );
	for ( i = 0; i < tr.numShaders; i++ ) {
		dump_shader( tr.shaders[i] );
	}
	D( "sorted" );
	for ( i = 0; i < tr.numShaders; i++ ) {
		D( " %d", index_of( tr.sortedShaders[i] ) );
	}
	D( "\nspecial %d %d %d %d %d\n", index_of( tr.defaultShader ), index_of( tr.shadowShader ),
		index_of( tr.projectionShadowShader ), index_of( tr.flareShader ), index_of( tr.sunShader ) );
	D( "sun %08x %08x %08x / %08x %08x %08x\n", fbits( tr.sunLight[0] ), fbits( tr.sunLight[1] ), fbits( tr.sunLight[2] ),
		fbits( tr.sunDirection[0] ), fbits( tr.sunDirection[1] ), fbits( tr.sunDirection[2] ) );
	D( "commands" );
	for ( i = 0; i < num_cmd_sorts; i++ ) {
		D( " %08x", backEndData[0]->drawSurfs[i].sort );
	}
	D( "\n" );
	return dump_text.buf;
}

/* ---- for the invariant check -------------------------------------------- */

int s_num_shaders( void ) {
	return tr.numShaders;
}

shader_t *s_shader( int i, int sorted ) {
	return sorted ? tr.sortedShaders[i] : tr.shaders[i];
}

shader_t *s_special( int which ) {
	switch ( which ) {
	case 0: return tr.defaultShader;
	case 1: return tr.shadowShader;
	case 2: return tr.projectionShadowShader;
	case 3: return tr.flareShader;
	default: return tr.sunShader;
	}
}

/* ---- layout ------------------------------------------------------------- */

const int s_layout[] = {
	sizeof( shader_t ), offsetof( shader_t, lightmapIndex ), offsetof( shader_t, sort ), offsetof( shader_t, surfaceFlags ),
	offsetof( shader_t, sky ), offsetof( shader_t, fogParms ), offsetof( shader_t, portalRange ), offsetof( shader_t, multitextureEnv ),
	offsetof( shader_t, fogPass ), offsetof( shader_t, numDeforms ), offsetof( shader_t, deforms ), offsetof( shader_t, numUnfoggedPasses ),
	offsetof( shader_t, stages ), offsetof( shader_t, optimalStageIteratorFunc ), offsetof( shader_t, clampTime ), offsetof( shader_t, timeOffset ),
	offsetof( shader_t, currentShader ), offsetof( shader_t, expireTime ), offsetof( shader_t, remappedShader ), offsetof( shader_t, shaderStates ),
	offsetof( shader_t, next ), offsetof( shader_t, askedLightmap ),
	sizeof( shaderStage_t ), offsetof( shaderStage_t, bundle ), offsetof( shaderStage_t, rgbWave ), offsetof( shaderStage_t, rgbGen ),
	offsetof( shaderStage_t, alphaWave ), offsetof( shaderStage_t, constantColor ), offsetof( shaderStage_t, stateBits ), offsetof( shaderStage_t, isDetail ),
	sizeof( textureBundle_t ), offsetof( textureBundle_t, numImageAnimations ), offsetof( textureBundle_t, tcGen ), offsetof( textureBundle_t, tcGenVectors ),
	offsetof( textureBundle_t, numTexMods ), offsetof( textureBundle_t, texMods ), offsetof( textureBundle_t, videoMapHandle ), offsetof( textureBundle_t, isVideoMap ),
	sizeof( texModInfo_t ), offsetof( texModInfo_t, wave ), offsetof( texModInfo_t, matrix ), offsetof( texModInfo_t, translate ),
	offsetof( texModInfo_t, rotateSpeed ), sizeof( deformStage_t ), offsetof( deformStage_t, deformationWave ), offsetof( deformStage_t, bulgeSpeed ),
	sizeof( waveForm_t ), sizeof( skyParms_t ), offsetof( skyParms_t, innerbox ), sizeof( fogParms_t ),
	/* constants */
	MAX_SHADERS, MAX_SHADER_STAGES, TR_MAX_TEXMODS, MAX_IMAGE_ANIMATIONS, MAX_SHADER_DEFORMS, MAX_STATES_PER_SHADER,
	GL_MODULATE, GL_ADD, GL_DECAL, SS_STENCIL_SHADOW, SS_NEAREST, SS_UNDERWATER, SS_BLEND1, CGEN_CONST, AGEN_CONST,
	TCGEN_VECTOR, DEFORM_TEXT0, TMOD_ENTITY_TRANSLATE, GLS_DEFAULT, GLS_ATEST_GE_80, CONTENTS_FOG, PRINT_WARNING,
};
const int s_layout_len = sizeof( s_layout ) / sizeof( s_layout[0] );
