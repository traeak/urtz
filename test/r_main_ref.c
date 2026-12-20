/* The reference and the stubs of src/render/main_test.zig: the original
 * code/renderer/tr_main.c (what it exports renamed ref_*; two faults fixed
 * there: the list's end, the plane of a triangle without an area), and what it
 * and src/render/main.zig need of the renderer.  Both work on the port's tr
 * and ri, which the test puts back between them.  What they call goes to a
 * log; the stubs that add surfaces do it with the side that is being tested. */
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../code/renderer/tr_local.h"

int u_ref;	/* which side runs */

static void port_AddDrawSurf( surfaceType_t *s, shader_t *sh, int fog, int dlight ) { R_AddDrawSurf( s, sh, fog, dlight ); }

#define R_CullLocalBox ref_R_CullLocalBox
#define R_CullLocalPointAndRadius ref_R_CullLocalPointAndRadius
#define R_CullPointAndRadius ref_R_CullPointAndRadius
#define R_LocalNormalToWorld ref_R_LocalNormalToWorld
#define R_LocalPointToWorld ref_R_LocalPointToWorld
#define R_TransformModelToClip ref_R_TransformModelToClip
#define R_TransformClipToWindow ref_R_TransformClipToWindow
#define myGlMultMatrix ref_myGlMultMatrix
#define R_RotateForEntity ref_R_RotateForEntity
#define R_RotateForViewer ref_R_RotateForViewer
#define R_SetupProjection ref_R_SetupProjection
#define R_SetupFrustum ref_R_SetupFrustum
#define R_PlaneForSurface ref_R_PlaneForSurface
#define R_SpriteFogNum ref_R_SpriteFogNum
#define R_AddDrawSurf ref_R_AddDrawSurf
#define R_DecomposeSort ref_R_DecomposeSort
#define R_SortDrawSurfs ref_R_SortDrawSurfs
#define R_AddEntitySurfaces ref_R_AddEntitySurfaces
#define R_DebugPolygon ref_R_DebugPolygon
#define R_RenderView ref_R_RenderView
#define R_WorldToLocal ref_R_WorldToLocal
#define entitySurface ref_entitySurface
void ref_R_LocalPointToWorld( vec3_t local, vec3_t world );
void ref_R_LocalNormalToWorld( vec3_t local, vec3_t world );
int ref_R_CullPointAndRadius( vec3_t pt, float radius );
void ref_R_DecomposeSort( unsigned sort, int *entityNum, shader_t **shader, int *fogNum, int *dlightMap );
void ref_R_RenderView( viewParms_t *parms );
/* the port has them: only declare them here */
#define trGlobals_t extern trGlobals_t
#define refimport_t extern refimport_t
#include "../code/renderer/tr_main.c"
#undef trGlobals_t
#undef refimport_t

backEndState_t	backEnd;
glconfig_t		glConfig;
rhiApi_t		rhi;
shaderCommands_t tess;

static cvar_t cvars[7];
cvar_t *r_nocull = &cvars[0], *r_znear = &cvars[1], *r_noportals = &cvars[2], *r_fastsky = &cvars[3], *r_portalOnly = &cvars[4],
	*r_drawentities = &cvars[5], *r_debugSurface = &cvars[6];
void u_cvar( int i, float value ) { cvars[i].value = value; cvars[i].integer = (int)value; }

/* ---- the log --------------------------------------------------------------- */

static char log_buf[1 << 18];
static size_t log_len;

static void logf_( const char *fmt, ... ) {
	va_list ap;
	int n;
	if ( sizeof( log_buf ) - log_len < 4096 ) {
		return;
	}
	va_start( ap, fmt );
	n = vsnprintf( log_buf + log_len, 4096, fmt, ap );
	va_end( ap );
	log_len += n < 4096 ? n : 4095;
}
const char *u_log( size_t *len ) { *len = log_len; return log_buf; }

/* every NaN is the same: which one it is is up to the compiler */
static unsigned long long hash( const void *p, size_t size ) {
	uint64_t h = 14695981039346656037ull;
	size_t i;
	for ( i = 0; i + 4 <= size; i += 4 ) {
		unsigned w;
		memcpy( &w, (const byte *)p + i, 4 );
		if ( ( w & 0x7fffffff ) > 0x7f800000 ) {
			w = 0x7fc00000;
		}
		h = ( h ^ w ) * 1099511628211ull;
	}
	return h;
}

static jmp_buf drop;
static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char text[2048];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( text, sizeof( text ), fmt, ap );
	va_end( ap );
	logf_( "print %d: %s\n", level, text );
}
static void QDECL stub_Error( int level, const char *fmt, ... ) {
	char text[2048];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( text, sizeof( text ), fmt, ap );
	va_end( ap );
	logf_( "error %d: %s\n", level, text );
	longjmp( drop, 1 );
}
void QDECL Com_Error( int level, const char *fmt, ... ) { (void)level; (void)fmt; logf_( "Com_Error\n" ); longjmp( drop, 1 ); }
void QDECL Com_Printf( const char *fmt, ... ) { (void)fmt; logf_( "Com_Printf\n" ); }

/* f with the log empty, up to its end or an error; which of them */
int u_run( int ref, void (*f)( void * ), void *arg ) {
	log_len = 0;
	u_ref = ref;
	if ( setjmp( drop ) ) {
		return 1;
	}
	f( arg );
	return 0;
}

/* ---- the rest of the renderer ---------------------------------------------- */

typedef struct {
	surfaceType_t	*surface;
	shader_t		*shader;
	int				fog, dlight;
} add_t;
/* what the world, polygons and models add; the first view's, then the others' */
add_t	u_adds[70000];
int		u_num_world, u_num_polys, u_num_model;
vec3_t	u_bounds[2];
shader_t u_shaders[64];
model_t	u_models[8];
/* what a mirror's surface puts into the batch */
int		u_fill_verts, u_fill_indexes;

static void addAll( const add_t *a, int n ) {
	for ( ; n > 0; n--, a++ ) {
		( u_ref ? ref_R_AddDrawSurf : port_AddDrawSurf )( a->surface, a->shader, a->fog, a->dlight );
	}
}
void R_AddWorldSurfaces( void ) {
	logf_( "world: count %d portal %d mirror %d or %llx view %llx\n", tr.viewCount, tr.viewParms.isPortal, tr.viewParms.isMirror,
		hash( &tr.or, sizeof( tr.or ) ), hash( &tr.viewParms, sizeof( tr.viewParms ) ) );
	tr.currentEntityNum = ENTITYNUM_WORLD;
	tr.shiftedEntityNum = tr.currentEntityNum << QSORT_ENTITYNUM_SHIFT;
	memcpy( tr.viewParms.visBounds, u_bounds, sizeof( u_bounds ) );
	addAll( u_adds, u_num_world );
}
void R_AddPolygonSurfaces( void ) {
	logf_( "polygons\n" );
	tr.currentEntityNum = ENTITYNUM_WORLD;
	tr.shiftedEntityNum = tr.currentEntityNum << QSORT_ENTITYNUM_SHIFT;
	addAll( u_adds + u_num_world, u_num_polys );
}
static void model( const char *what, trRefEntity_t *ent ) {
	logf_( "%s: entity %d %d or %llx view %llx\n", what, (int)( ent - tr.refdef.entities ), ent == tr.currentEntity,
		hash( &tr.or, sizeof( tr.or ) ), hash( &tr.viewParms, sizeof( tr.viewParms ) ) );
	addAll( u_adds + u_num_world + u_num_polys, u_num_model );
}
void R_AddMD3Surfaces( trRefEntity_t *ent ) { model( "md3", ent ); }
void R_AddBrushModelSurfaces( trRefEntity_t *ent ) { model( "brush", ent ); }
shader_t *R_GetShaderByHandle( qhandle_t h ) {
	logf_( "shader %d\n", h );
	return &u_shaders[h & 63];
}
model_t *R_GetModelByHandle( qhandle_t h ) {
	logf_( "model %d\n", h );
	return h < 0 ? NULL : &u_models[h & 7];
}
void R_AddDrawSurfCmd( drawSurf_t *surfs, int n ) {
	int i;
	uint64_t h = 1;
	for ( i = 0; i < n; i++ ) {
		h = ( h ^ surfs[i].sort ) * 1099511628211ull;
		/* each side has an entitySurface of its own */
		h = ( h ^ ( *surfs[i].surface == SF_ENTITY ? 1 : (uintptr_t)surfs[i].surface ) ) * 1099511628211ull;
	}
	logf_( "draw %d from %d: %llx view %llx\n", n, (int)( surfs - tr.refdef.drawSurfs ), (unsigned long long)h, hash( &tr.viewParms, sizeof( tr.viewParms ) ) );
}
void R_SyncRenderThread( void ) { logf_( "sync\n" ); }

void RB_BeginSurface( shader_t *shader, int fogNum ) {
	logf_( "begin %d fog %d or %llx\n", shader->index, fogNum, hash( &tr.or, sizeof( tr.or ) ) );
	tess.numIndexes = 0;
	tess.numVertexes = 0;
	tess.shader = shader;
	tess.fogNum = fogNum;
}
/* the vertexes are the test's already */
static void fill( void *surface ) {
	logf_( "surface %d\n", *(int *)surface );
	tess.numVertexes = u_fill_verts;
	tess.numIndexes = u_fill_indexes;
}
void (*rb_surfaceTable[SF_NUM_SURFACE_TYPES])( void * ) = { fill, fill, fill, fill, fill, fill, fill, fill, fill, fill, fill };

static void stub_Draw( const rhiDraw_t *d ) {
	logf_( "draw %d %d %d state %lx cull %d offset %d verts %d indexes %d %llx xyz %d %llx color %g %g %g %g image %d %d colors %d\n",
		d->source, d->primitive, d->stencil, d->stateBits, d->cullType, d->polygonOffset, d->numVertexes, d->numIndexes,
		hash( d->indexes, d->numIndexes * sizeof( glIndex_t ) ), d->xyzStride, hash( d->xyz, d->xyzStride * d->numVertexes ),
		d->color[0], d->color[1], d->color[2], d->color[3], d->image[0] == tr.whiteImage, d->image[1] != NULL, d->colors != NULL );
}
static void stub_SetDepthRange( float a, float b ) { logf_( "range %g %g\n", a, b ); }
void RB_DrawDebugLines( int numLines, const vec4_t *xyz, const float color[4], unsigned long stateBits ) {
	unsigned long long h = 0;
	int i;
	for ( i = 0; i < numLines * 2; i++ ) {	/* the C leaves the fourth unset */
		h = h * 31 + hash( xyz[i], sizeof( vec3_t ) );
	}
	logf_( "lines %d %llx %g %g %g %g %lx\n", numLines, h, color[0], color[1], color[2], color[3], stateBits );
}

int		u_debug_points;
float	u_debug[300][3];
static void stub_DrawDebugSurface( void (*poly)( int color, int numPoints, float *points ) ) {
	logf_( "debug surface\n" );
	poly( u_debug_points * 5 + 3, u_debug_points, u_debug[0] );
}

void u_init( void ) {
	ri.Printf = stub_Printf;
	ri.Error = stub_Error;
	ri.CM_DrawDebugSurface = stub_DrawDebugSurface;
	rhi.Draw = stub_Draw;
	rhi.SetDepthRange = stub_SetDepthRange;
}

void u_sizes( size_t out[8] ) {
	out[0] = sizeof( trGlobals_t ); out[1] = sizeof( viewParms_t ); out[2] = sizeof( trRefEntity_t ); out[3] = offsetof( trGlobals_t, models );
	out[4] = sizeof( drawSurf_t ); out[5] = sizeof( refimport_t ); out[6] = sizeof( shader_t ); out[7] = SF_NUM_SURFACE_TYPES;
}
