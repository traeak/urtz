/*
 * The renderer's world map loader, two ways, for src/render/bsp_test.zig:
 * the original code/renderer/tr_bsp.c (its symbols renamed ref_*) and the
 * Zig port (src/render/bsp.zig, curve.zig and stitch.zig), over stubs of the
 * rest of the renderer.  The reference subdivides with tr_curve.c, compiled
 * with its functions renamed ref_* (build.zig).
 *
 * The stubs log what a loader asks of the renderer (shaders found, images
 * created, models allocated, shaders remapped, messages printed) so the two
 * logs can be compared; r_compare() compares the two worlds, pointers as
 * indexes.  ri.Error longjmps back to r_try_load with the message.
 */
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define s_worldData ref_s_worldData
#define c_subdivisions ref_c_subdivisions
#define c_gridVerts ref_c_gridVerts
#define RE_LoadWorldMap ref_RE_LoadWorldMap
#define RE_SetWorldVisData ref_RE_SetWorldVisData
#define R_GetEntityToken ref_R_GetEntityToken
#define R_LoadLightGrid ref_R_LoadLightGrid
#define R_LoadEntities ref_R_LoadEntities
#define R_MergedWidthPoints ref_R_MergedWidthPoints
#define R_MergedHeightPoints ref_R_MergedHeightPoints
#define R_FixSharedVertexLodError_r ref_R_FixSharedVertexLodError_r
#define R_FixSharedVertexLodError ref_R_FixSharedVertexLodError
#define R_StitchPatches ref_R_StitchPatches
#define R_TryStitchingPatch ref_R_TryStitchingPatch
#define R_StitchAllPatches ref_R_StitchAllPatches
#define R_MovePatchSurfacesToHunk ref_R_MovePatchSurfacesToHunk
#define R_SubdividePatchToGrid ref_R_SubdividePatchToGrid
#define R_GridInsertColumn ref_R_GridInsertColumn
#define R_GridInsertRow ref_R_GridInsertRow
#define R_FreeSurfaceGridMesh ref_R_FreeSurfaceGridMesh
#define R_CreateSurfaceGridMesh ref_R_CreateSurfaceGridMesh
#include "../code/renderer/tr_bsp.c"
#undef s_worldData
#undef c_subdivisions
#undef c_gridVerts
#undef RE_LoadWorldMap
#undef RE_SetWorldVisData
#undef R_GetEntityToken
#undef R_LoadLightGrid
#undef R_LoadEntities
#undef R_MergedWidthPoints
#undef R_MergedHeightPoints
#undef R_FixSharedVertexLodError_r
#undef R_FixSharedVertexLodError
#undef R_StitchPatches
#undef R_TryStitchingPatch
#undef R_StitchAllPatches
#undef R_MovePatchSurfacesToHunk
#undef R_SubdividePatchToGrid
#undef R_GridInsertColumn
#undef R_GridInsertRow
#undef R_FreeSurfaceGridMesh
#undef R_CreateSurfaceGridMesh

/* The Zig side. */
extern world_t s_worldData;
void RE_LoadWorldMap( const char *name );
void RE_SetWorldVisData( const byte *vis );
qboolean R_GetEntityToken( char *buffer, int size );

/* ---- the log ------------------------------------------------------------- */

static char *log_buf;
static size_t log_len, log_cap;

static void logf_( const char *fmt, ... ) {
	va_list ap;
	int n;

	for ( ;; ) {
		size_t room = log_cap - log_len;
		va_start( ap, fmt );
		n = vsnprintf( log_buf ? log_buf + log_len : NULL, room, fmt, ap );
		va_end( ap );
		if ( n >= 0 && (size_t)n < room ) {
			log_len += n;
			return;
		}
		log_cap = log_cap * 2 + n + 4096;
		log_buf = realloc( log_buf, log_cap );
	}
}

/* ---- the engine and the renderer --------------------------------------- */

trGlobals_t tr;
glconfig_t glConfig;
refimport_t ri;

static cvar_t cv_mapOverBrightBits, cv_vertexLight, cv_lightmap, cv_fullbright, cv_singleShader, cv_subdivisions;
cvar_t *r_mapOverBrightBits = &cv_mapOverBrightBits;
cvar_t *r_vertexLight = &cv_vertexLight;
cvar_t *r_lightmap = &cv_lightmap;
cvar_t *r_fullbright = &cv_fullbright;
cvar_t *r_singleShader = &cv_singleShader;
cvar_t *r_subdivisions = &cv_subdivisions;
static cvar_t cv_detail;
cvar_t *r_curveDetail = &cv_detail; /* 0, as 1: curve_test.zig has the others */
static cvar_t cv_merge;
cvar_t *r_mergeLightmaps = &cv_merge; /* 0, as tr_bsp.c has none; see r_merge */
static cvar_t cv_relief;
cvar_t *r_relief = &cv_relief; /* 0, as tr_bsp.c has none */
image_t *R_FindImageFile( const char *name, qboolean mipmap, qboolean allowPicmip, int glWrapClampMode ) {
	abort(); /* only with r_relief */
}

static jmp_buf r_jmp;
static char r_err[1024];

static void QDECL stub_Error( int level, const char *fmt, ... ) {
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( r_err, sizeof r_err, fmt, ap );
	va_end( ap );
	longjmp( r_jmp, 1 );
}

void QDECL Com_Error( int level, const char *fmt, ... ) {
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( r_err, sizeof r_err, fmt, ap );
	va_end( ap );
	longjmp( r_jmp, 1 );
}

void QDECL Com_Printf( const char *fmt, ... ) {
	(void)fmt;
}

static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char msg[4096];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "print %d %s", level, msg );
}

/* The hunk: a zeroed arena, 32-byte rounded as Hunk_Alloc. */
static byte *hunk;
static size_t hunk_used, hunk_size = (size_t)1 << 28;

static int hunk_down;

static void *stub_Hunk_Alloc( int size, ha_pref pref ) {
	void *p;
	(void)pref;
	if ( !hunk ) {
		hunk = calloc( hunk_size, 1 );
	}
	size = ( size + 31 ) & ~31;
	if ( hunk_used + size > hunk_size ) {
		stub_Error( ERR_DROP, "Hunk_Alloc failed on %i", size );
	}
	/* (the engine's hunk gives the high side, which grows down, when
	   temporary memory is in use, as the map file is) */
	p = hunk_down ? hunk + hunk_size - hunk_used - size : hunk + hunk_used;
	hunk_used += size;
	return p;
}

/* ri.Malloc/ri.Free as the zone, but stricter: freed blocks are filled with
   0xaa (as Z_Free does), and each block is followed by 16 bytes that differ
   from call to call, so a read of a freed block or past the end of one
   shows as a difference between the two loaders. */
static unsigned malloc_calls;

static void *stub_Malloc( int bytes ) {
	size_t n = bytes > 0 ? bytes : 1;
	size_t *p = calloc( 1, sizeof( size_t ) * 2 + n + 16 );
	unsigned char *tail = (unsigned char *)( p + 2 ) + n;
	p[0] = n;
	malloc_calls++;
	for ( int k = 0 ; k < 16 ; k++ ) {
		tail[k] = (unsigned char)( malloc_calls * 131 + k * 7 + 1 );
	}
	return p + 2;
}

static void stub_Free( void *ptr ) {
	size_t *p = (size_t *)ptr - 2;
	memset( ptr, 0xaa, p[0] );
	free( p );
}

/* The map file: FS_ReadFile hands out a copy, which must come back. */
static const byte *file_data;
static int file_len;
static int files_out;

static int stub_FS_ReadFile( const char *name, void **buf ) {
	byte *b;
	if ( !file_data ) {
		*buf = NULL;
		return -1;
	}
	b = malloc( file_len + 1 );
	memcpy( b, file_data, file_len );
	b[file_len] = 0;
	*buf = b;
	files_out++;
	return file_len;
}

static void stub_FS_FreeFile( void *buf ) {
	files_out--;
	free( buf );
}

void R_SyncRenderThread( void ) {
	logf_( "sync\n" );
}

/* Shaders, interned by name and lightmap; flags from the name. */
typedef struct sh_s {
	struct sh_s *next;
	shader_t s;
	shaderStage_t stage[2];
	texModInfo_t mod;
} sh_t;
static sh_t *shaders;
static shader_t default_shader;

shader_t *R_ShaderWithoutGrain( shader_t *like ) {
	return like;
}

shader_t *R_FindShader( const char *name, int lightmapIndex, qboolean mipRawImage ) {
	sh_t *p;
	unsigned h = 0;
	const char *c;

	logf_( "shader %s %d\n", name, lightmapIndex );
	for ( p = shaders ; p ; p = p->next ) {
		if ( !strcmp( p->s.name, name ) && p->s.lightmapIndex == lightmapIndex ) {
			return &p->s;
		}
	}
	p = calloc( 1, sizeof *p );
	Q_strncpyz( p->s.name, name, sizeof p->s.name );
	p->s.lightmapIndex = lightmapIndex;
	p->s.defaultShader = strstr( name, "missing" ) != NULL;
	p->s.isSky = strstr( name, "sky" ) != NULL;
	for ( c = name ; *c ; c++ ) {
		h = h * 31 + (byte)*c;
	}
	p->s.fogParms.color[0] = ( h & 255 ) / 255.0f;
	p->s.fogParms.color[1] = ( ( h >> 8 ) & 255 ) / 255.0f;
	p->s.fogParms.color[2] = ( ( h >> 16 ) & 255 ) / 255.0f;
	p->s.fogParms.depthForOpaque = h % 3 == 0 ? 0.5f : (float)( ( h >> 24 ) * 4 );
	/* a texture and, with a number for one, a lightmap: some use the
	   lightmap's coordinates in a way that r_mergeLightmaps can't move */
	p->s.stages[0] = &p->stage[0];
	p->stage[0].bundle[0].tcGen = TCGEN_TEXTURE;
	if ( lightmapIndex >= 0 ) {
		p->s.stages[1] = &p->stage[1];
		p->stage[1].bundle[0].tcGen = TCGEN_LIGHTMAP;
		p->stage[1].bundle[0].isLightmap = qtrue;
		if ( h % 5 == 0 ) {
			p->stage[0].bundle[0].tcGen = TCGEN_LIGHTMAP;
		} else if ( h % 5 == 1 ) {
			p->stage[1].bundle[0].numTexMods = 1;
			p->stage[1].bundle[0].texMods = &p->mod;
		} else if ( h % 5 == 2 ) {	/* both at once */
			p->stage[0].bundle[1] = p->stage[1].bundle[0];
			p->s.stages[1] = NULL;
		}
	}
	p->next = shaders;
	shaders = p;
	return &p->s;
}

/* The last lightmaps' pixels, by number */
static byte *lightmap_pics[MAX_LIGHTMAPS];

const byte *r_lightmap_pixels( int i ) {
	return lightmap_pics[i];
}

/* and where their light comes from, with r_relief */
static byte *lightfrom_pics[MAX_LIGHTMAPS];

const byte *r_lightfrom_pixels( int i ) {
	return tr.lightmaps[i] && tr.lightmaps[i]->relief ? lightfrom_pics[i] : NULL;
}

/* Images: logged with a hash of their pixels. */
image_t *R_CreateImage( const char *name, const byte *pic, int width, int height, qboolean mipmap,
	qboolean allowPicmip, int glWrapClampMode ) {
	uint64_t h = 1469598103934665603ull;
	int i;
	image_t *img;

	for ( i = 0 ; i < width * height * 4 ; i++ ) {
		h = ( h ^ pic[i] ) * 1099511628211ull;
	}
	logf_( "image %s %dx%d %d %d %d %016llx\n", name, width, height, mipmap, allowPicmip, glWrapClampMode,
		(unsigned long long)h );
	if ( sscanf( name, "*lightmap%d", &i ) == 1 && i < MAX_LIGHTMAPS ) {
		free( lightmap_pics[i] );
		lightmap_pics[i] = malloc( width * height * 4 );
		memcpy( lightmap_pics[i], pic, width * height * 4 );
	}
	if ( sscanf( name, "*lightfrom%d", &i ) == 1 && i < MAX_LIGHTMAPS ) {
		free( lightfrom_pics[i] );
		lightfrom_pics[i] = malloc( width * height * 4 );
		memcpy( lightfrom_pics[i], pic, width * height * 4 );
	}
	img = calloc( 1, sizeof *img );
	Q_strncpyz( img->imgName, name, sizeof img->imgName );
	return img;
}

/* Models: a table that can run out. */
static model_t models[MAX_MOD_KNOWN];
static int num_models, max_models = MAX_MOD_KNOWN;

model_t *R_AllocModel( void ) {
	model_t *m;
	if ( num_models >= max_models ) {
		logf_( "model full\n" );
		return NULL;
	}
	m = &models[num_models];
	memset( m, 0, sizeof *m );
	m->index = num_models++;
	logf_( "model\n" );
	return m;
}

void R_RemapShader( const char *oldShader, const char *newShader, const char *timeOffset ) {
	logf_( "remap %s %s %s\n", oldShader, newShader, timeOffset );
}

/* ---- the test's API -------------------------------------------------------- */

/* Settings for the next loads. */
void r_settings( int mapOverBrightBits, int overbrightBits, int vertexLight, int lightmap, int fullbright,
	int singleShader, float subdivisions, int maxModels ) {
	cv_mapOverBrightBits.integer = mapOverBrightBits;
	tr.overbrightBits = overbrightBits;
	cv_vertexLight.integer = vertexLight;
	cv_lightmap.integer = lightmap;
	cv_fullbright.integer = fullbright;
	cv_singleShader.integer = singleShader;
	cv_subdivisions.value = subdivisions;
	cv_subdivisions.integer = (int)subdivisions;
	max_models = maxModels;
}

/* r_mergeLightmaps, for cards with textures up to this size (0: off) */
void r_merge( int largest ) {
	cv_merge.integer = largest != 0;
	glConfig.maxTextureSize = largest;
}

void r_relief_on( int on ) {
	cv_relief.value = on;
}

void r_permedia2( int on ) {
	glConfig.hardwareType = on ? GLHW_PERMEDIA2 : GLHW_GENERIC;
}

/* As the client gives it to either side. */
void r_set_vis( const byte *vis ) {
	tr.externalVisData = NULL;
	ref_RE_SetWorldVisData( vis );
	if ( tr.externalVisData != vis ) abort();
	tr.externalVisData = NULL;
	RE_SetWorldVisData( vis );
	if ( tr.externalVisData != vis ) abort();
}

/* The next loads find a map loaded already. */
static int loaded_already;
void r_loaded_already( int on ) {
	loaded_already = on;
}

/* Before a pair of loads (the models they allocate are kept, the Zig
   side's first). */
void r_reset( void ) {
	static int init;
	if ( !init ) {
		init = 1;
		ri.Printf = stub_Printf;
		ri.Error = stub_Error;
		ri.Hunk_Alloc = stub_Hunk_Alloc;
		ri.Malloc = stub_Malloc;
		ri.Free = stub_Free;
		ri.FS_ReadFile = stub_FS_ReadFile;
		ri.FS_FreeFile = stub_FS_FreeFile;
		Q_strncpyz( default_shader.name, "<default>", sizeof default_shader.name );
		r_settings( 0, 0, 0, 0, 0, 0, 4, MAX_MOD_KNOWN );
	}
	num_models = 0;
	files_out = 0;
}

/* Loads data as name the one way or the other: 0, or -1 with r_error(). */
int r_try_load( int ref, const char *name, const byte *data, int len ) {
	tr.worldMapLoaded = loaded_already;
	VectorSet( tr.sunDirection, 7, 7, 7 );
	tr.world = NULL;
	tr.numLightmaps = 0;
	tr.defaultShader = &default_shader;
	tr.identityLight = 1.0f / ( 1 << tr.overbrightBits );
	memset( tr.lightmaps, 0, sizeof tr.lightmaps );
	file_data = data;
	file_len = len;
	log_len = 0;
	if ( log_buf ) {
		log_buf[0] = 0;
	}
	r_err[0] = 0;
	if ( setjmp( r_jmp ) ) {
		return -1;
	}
	if ( ref ) {
		ref_RE_LoadWorldMap( name );
	} else {
		RE_LoadWorldMap( name );
	}
	logf_( "sun %.9g %.9g %.9g loaded %d\n", tr.sunDirection[0], tr.sunDirection[1], tr.sunDirection[2], tr.worldMapLoaded );
	return 0;
}

const char *r_error( void ) {
	return r_err;
}

const char *r_log( void ) {
	return log_buf ? log_buf : "";
}

int r_files_out( void ) {
	return files_out;
}

void r_hunk_reset( void ) {
	if ( hunk ) {
		memset( hunk_down ? hunk + hunk_size - hunk_used : hunk, 0, hunk_used );
	}
	hunk_used = 0;
}

/* Allocations from the top down (after a reset). */
void r_hunk_down( int on ) {
	r_hunk_reset();
	hunk_down = on;
}

size_t r_hunk_used( void ) {
	return hunk_used;
}

const void *r_tr_world( void ) {
	return tr.world;
}

int r_num_lightmaps( void ) {
	return tr.numLightmaps;
}

/* ---- comparing the worlds ------------------------------------------------- */

static char diff[512];

#define DIFF( ... ) do { snprintf( diff, sizeof diff, __VA_ARGS__ ); return diff; } while ( 0 )
#define IDX( w, base, p ) ( (p) ? (long)( (p) - (w)->base ) : -1L )

static int grid_bytes( const srfGridMesh_t *g ) {
	return (int)( (byte *)&g->verts[g->width * g->height] - (byte *)g );
}

static const char *compare_surface( int i, const msurface_t *z, const msurface_t *r ) {
	const surfaceType_t *zd = z->data, *rd = r->data;

	if ( z->shader != r->shader ) DIFF( "surface %d: shader %s / %s", i, z->shader ? z->shader->name : "-", r->shader ? r->shader->name : "-" );
	if ( z->fogIndex != r->fogIndex ) DIFF( "surface %d: fog %d / %d", i, z->fogIndex, r->fogIndex );
	if ( z->viewCount != r->viewCount ) DIFF( "surface %d: viewCount", i );
	if ( !zd || !rd ) {
		if ( zd != rd ) DIFF( "surface %d: data", i );
		return NULL;
	}
	if ( *zd != *rd ) DIFF( "surface %d: type %d / %d", i, *zd, *rd );
	switch ( *zd ) {
	case SF_SKIP:
		break;
	case SF_FACE: {
		const srfSurfaceFace_t *a = (const void *)zd, *b = (const void *)rd;
		int n = a->ofsIndices + a->numIndices * 4;
		if ( a->numPoints != b->numPoints || a->numIndices != b->numIndices || a->ofsIndices != b->ofsIndices )
			DIFF( "surface %d: face %d %d %d / %d %d %d", i, a->numPoints, a->numIndices, a->ofsIndices, b->numPoints, b->numIndices, b->ofsIndices );
		if ( memcmp( a, b, n ) ) DIFF( "surface %d: face data", i );
		break;
	}
	case SF_GRID: {
		const srfGridMesh_t *a = (const void *)zd, *b = (const void *)rd;
		if ( a->width != b->width || a->height != b->height ) DIFF( "surface %d: grid %dx%d / %dx%d", i, a->width, a->height, b->width, b->height );
		if ( memcmp( a, b, offsetof( srfGridMesh_t, widthLodError ) ) ) DIFF( "surface %d: grid header", i );
		if ( memcmp( a->verts, b->verts, grid_bytes( a ) - offsetof( srfGridMesh_t, verts ) ) ) DIFF( "surface %d: grid verts", i );
		for ( int k = 0 ; k < a->width ; k++ ) {
			if ( memcmp( &a->widthLodError[k], &b->widthLodError[k], 4 ) )
				DIFF( "surface %d: grid %dx%d width lod error %d: %.9g / %.9g", i, a->width, a->height, k, a->widthLodError[k], b->widthLodError[k] );
		}
		for ( int k = 0 ; k < a->height ; k++ ) {
			if ( memcmp( &a->heightLodError[k], &b->heightLodError[k], 4 ) )
				DIFF( "surface %d: grid %dx%d height lod error %d: %.9g / %.9g", i, a->width, a->height, k, a->heightLodError[k], b->heightLodError[k] );
		}
		break;
	}
	case SF_TRIANGLES: {
		const srfTriangles_t *a = (const void *)zd, *b = (const void *)rd;
		if ( a->numVerts != b->numVerts || a->numIndexes != b->numIndexes ) DIFF( "surface %d: triangle counts", i );
		if ( memcmp( a, b, offsetof( srfTriangles_t, numIndexes ) ) ) DIFF( "surface %d: triangle header", i );
		if ( (byte *)a->verts != (byte *)( a + 1 ) || (byte *)a->indexes != (byte *)( a->verts + a->numVerts ) ) DIFF( "surface %d: triangle layout", i );
		if ( memcmp( a->verts, b->verts, a->numVerts * sizeof( drawVert_t ) ) ) DIFF( "surface %d: triangle verts", i );
		if ( memcmp( a->indexes, b->indexes, a->numIndexes * 4 ) ) DIFF( "surface %d: triangle indexes", i );
		break;
	}
	case SF_FLARE:
		if ( memcmp( zd, rd, sizeof( srfFlare_t ) ) ) DIFF( "surface %d: flare", i );
		break;
	default:
		DIFF( "surface %d: unknown type %d", i, *zd );
	}
	return NULL;
}

/* NULL, or what differs. */
const char *r_compare( void ) {
	const world_t *z = &s_worldData, *r = &ref_s_worldData;
	int i, n;

	if ( strcmp( z->name, r->name ) || strcmp( z->baseName, r->baseName ) ) DIFF( "names %s %s / %s %s", z->name, z->baseName, r->name, r->baseName );
	if ( z->dataSize != r->dataSize ) DIFF( "dataSize %d / %d", z->dataSize, r->dataSize );
	if ( z->numShaders != r->numShaders || memcmp( z->shaders, r->shaders, z->numShaders * sizeof( dshader_t ) ) ) DIFF( "shaders" );
	if ( z->numplanes != r->numplanes || memcmp( z->planes, r->planes, z->numplanes * sizeof( cplane_t ) ) ) DIFF( "planes" );
	if ( z->numfogs != r->numfogs || memcmp( z->fogs, r->fogs, z->numfogs * sizeof( fog_t ) ) ) DIFF( "fogs" );

	if ( z->numsurfaces != r->numsurfaces ) DIFF( "surfaces %d / %d", z->numsurfaces, r->numsurfaces );
	for ( i = 0 ; i < z->numsurfaces ; i++ ) {
		const char *d = compare_surface( i, &z->surfaces[i], &r->surfaces[i] );
		if ( d ) return d;
	}

	if ( z->nummarksurfaces != r->nummarksurfaces ) DIFF( "marksurfaces" );
	for ( i = 0 ; i < z->nummarksurfaces ; i++ ) {
		if ( IDX( z, surfaces, z->marksurfaces[i] ) != IDX( r, surfaces, r->marksurfaces[i] ) ) DIFF( "marksurface %d", i );
	}

	if ( z->numnodes != r->numnodes || z->numDecisionNodes != r->numDecisionNodes ) DIFF( "nodes %d %d / %d %d", z->numnodes, z->numDecisionNodes, r->numnodes, r->numDecisionNodes );
	for ( i = 0 ; i < z->numnodes ; i++ ) {
		const mnode_t *a = &z->nodes[i], *b = &r->nodes[i];
		if ( a->contents != b->contents || a->visframe != b->visframe || memcmp( a->mins, b->mins, sizeof a->mins ) || memcmp( a->maxs, b->maxs, sizeof a->maxs ) )
			DIFF( "node %d", i );
		if ( IDX( z, nodes, a->parent ) != IDX( r, nodes, b->parent ) ) DIFF( "node %d: parent %ld / %ld", i, IDX( z, nodes, a->parent ), IDX( r, nodes, b->parent ) );
		if ( a->contents == CONTENTS_NODE ) {
			if ( IDX( z, planes, a->plane ) != IDX( r, planes, b->plane ) ) DIFF( "node %d: plane", i );
			if ( IDX( z, nodes, a->children[0] ) != IDX( r, nodes, b->children[0] ) || IDX( z, nodes, a->children[1] ) != IDX( r, nodes, b->children[1] ) )
				DIFF( "node %d: children", i );
		} else {
			if ( a->cluster != b->cluster || a->area != b->area || a->nummarksurfaces != b->nummarksurfaces ) DIFF( "leaf %d", i );
			if ( a->nummarksurfaces > 0 && IDX( z, marksurfaces, a->firstmarksurface ) != IDX( r, marksurfaces, b->firstmarksurface ) )
				DIFF( "leaf %d: marksurfaces", i );
		}
	}

	if ( !z->bmodels != !r->bmodels ) DIFF( "bmodels" );

	if ( memcmp( z->lightGridOrigin, r->lightGridOrigin, sizeof z->lightGridOrigin ) || memcmp( z->lightGridSize, r->lightGridSize, sizeof z->lightGridSize )
		|| memcmp( z->lightGridInverseSize, r->lightGridInverseSize, sizeof z->lightGridInverseSize ) || memcmp( z->lightGridBounds, r->lightGridBounds, sizeof z->lightGridBounds ) )
		DIFF( "light grid: origin %g %g %g / %g %g %g, bounds %d %d %d / %d %d %d", z->lightGridOrigin[0], z->lightGridOrigin[1], z->lightGridOrigin[2],
			r->lightGridOrigin[0], r->lightGridOrigin[1], r->lightGridOrigin[2], z->lightGridBounds[0], z->lightGridBounds[1], z->lightGridBounds[2],
			r->lightGridBounds[0], r->lightGridBounds[1], r->lightGridBounds[2] );
	if ( !z->lightGridData != !r->lightGridData ) DIFF( "light grid data %p / %p", (void *)z->lightGridData, (void *)r->lightGridData );
	if ( z->lightGridData && memcmp( z->lightGridData, r->lightGridData, 8 * z->lightGridBounds[0] * z->lightGridBounds[1] * z->lightGridBounds[2] ) )
		DIFF( "light grid data" );

	if ( z->numClusters != r->numClusters || z->clusterBytes != r->clusterBytes ) DIFF( "clusters %d %d / %d %d", z->numClusters, z->clusterBytes, r->numClusters, r->clusterBytes );
	if ( !z->vis != !r->vis ) DIFF( "vis" );
	if ( z->vis && ( z->vis == tr.externalVisData ) != ( r->vis == tr.externalVisData ) ) DIFF( "vis shared" );
	if ( z->vis && memcmp( z->vis, r->vis, z->numClusters * z->clusterBytes ) ) DIFF( "vis data" );
	n = ( z->numClusters + 7 ) / 8;	/* the bits R_MarkLeaves reads */
	for ( i = 0 ; i < n ; i++ ) {
		if ( z->novis[i] != 0xff || r->novis[i] != 0xff ) DIFF( "novis" );
	}

	if ( strcmp( z->entityString, r->entityString ) ) DIFF( "entity string" );
	if ( z->entityParsePoint - z->entityString != r->entityParsePoint - r->entityString ) DIFF( "entity parse point" );
	return NULL;
}

/* The inline models the loads allocated, against each other: the Zig
   side's first half of models[], the reference's second. */
const char *r_compare_models( int half ) {
	int i;
	for ( i = 0 ; i < half ; i++ ) {
		const model_t *a = &models[i], *b = &models[half + i];
		if ( strcmp( a->name, b->name ) || a->type != b->type ) DIFF( "model %d: %s %d / %s %d", i, a->name, a->type, b->name, b->type );
		if ( memcmp( a->bmodel->bounds, b->bmodel->bounds, sizeof a->bmodel->bounds ) || a->bmodel->numSurfaces != b->bmodel->numSurfaces )
			DIFF( "model %d: bounds or surfaces", i );
		if ( a->bmodel->numSurfaces > 0 && a->bmodel->firstSurface - s_worldData.surfaces != b->bmodel->firstSurface - ref_s_worldData.surfaces )
			DIFF( "model %d: first surface", i );
		if ( a->bmodel - s_worldData.bmodels != i || b->bmodel - ref_s_worldData.bmodels != i ) DIFF( "model %d: bmodel", i );
	}
	return NULL;
}

int r_num_models( void ) {
	return num_models;
}

/* R_GetEntityToken's tokens, the whole string round and once more. */
const char *r_compare_tokens( void ) {
	char a[1024], b[1024];
	int i, ra, rb;
	for ( i = 0 ; i < 100000 ; i++ ) {
		ra = R_GetEntityToken( a, sizeof a );
		rb = ref_R_GetEntityToken( b, sizeof b );
		if ( ra != rb || strcmp( a, b ) ) DIFF( "token %d: %d '%s' / %d '%s'", i, ra, a, rb, b );
		if ( !ra && i ) {
			break;
		}
	}
	return NULL;
}

/* ---- layout, for src/render/bsp.zig's mirrors -------------------------------- */

const int r_layout[] = {
	sizeof( world_t ), offsetof( world_t, dataSize ), offsetof( world_t, shaders ), offsetof( world_t, bmodels ),
	offsetof( world_t, planes ), offsetof( world_t, nodes ), offsetof( world_t, surfaces ), offsetof( world_t, marksurfaces ),
	offsetof( world_t, fogs ), offsetof( world_t, lightGridOrigin ), offsetof( world_t, lightGridBounds ), offsetof( world_t, lightGridData ),
	offsetof( world_t, numClusters ), offsetof( world_t, vis ), offsetof( world_t, novis ), offsetof( world_t, entityParsePoint ),
	sizeof( mnode_t ), offsetof( mnode_t, parent ), offsetof( mnode_t, plane ), offsetof( mnode_t, children ), offsetof( mnode_t, cluster ),
	offsetof( mnode_t, firstmarksurface ), offsetof( mnode_t, nummarksurfaces ),
	sizeof( msurface_t ), offsetof( msurface_t, shader ), offsetof( msurface_t, fogIndex ), offsetof( msurface_t, data ),
	sizeof( bmodel_t ), offsetof( bmodel_t, firstSurface ), offsetof( bmodel_t, numSurfaces ),
	sizeof( fog_t ), offsetof( fog_t, colorInt ), offsetof( fog_t, parms ), offsetof( fog_t, hasSurface ), offsetof( fog_t, surface ),
	sizeof( srfSurfaceFace_t ), offsetof( srfSurfaceFace_t, plane ), offsetof( srfSurfaceFace_t, numPoints ), offsetof( srfSurfaceFace_t, ofsIndices ),
	offsetof( srfSurfaceFace_t, points ),
	sizeof( srfTriangles_t ), offsetof( srfTriangles_t, bounds ), offsetof( srfTriangles_t, numIndexes ), offsetof( srfTriangles_t, indexes ),
	offsetof( srfTriangles_t, numVerts ), offsetof( srfTriangles_t, verts ),
	sizeof( srfFlare_t ), offsetof( srfFlare_t, color ),
	sizeof( srfGridMesh_t ), offsetof( srfGridMesh_t, lodOrigin ), offsetof( srfGridMesh_t, lodRadius ), offsetof( srfGridMesh_t, width ),
	offsetof( srfGridMesh_t, widthLodError ), offsetof( srfGridMesh_t, verts ),
	sizeof( cplane_t ), sizeof( drawVert_t ), sizeof( dshader_t ),
	SF_SKIP, SF_FACE, SF_GRID, SF_TRIANGLES, SF_FLARE,
	LIGHTMAP_2D, LIGHTMAP_BY_VERTEX, MAX_FACE_POINTS, MAX_PATCH_SIZE, MAX_GRID_SIZE, MAX_LIGHTMAPS, SURF_NODRAW, BSP_VERSION,
};
const int r_layout_len = sizeof( r_layout ) / sizeof( r_layout[0] );
