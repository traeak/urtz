/* The reference and the stubs of src/render/world_test.zig: the original
 * code/renderer/tr_world.c and tr_light.c (what they export renamed ref_*;
 * faults fixed there: the lights of moving parts, 32 lights at once, the
 * light grid's edge, points in walls), and what they and src/render/world.zig
 * and light.zig need of the renderer.  Both work on the same tr and map, which
 * the test puts back between them.  What they call goes to a log. */
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../code/renderer/tr_local.h"

#define R_AddWorldSurfaces ref_R_AddWorldSurfaces
#define R_AddBrushModelSurfaces ref_R_AddBrushModelSurfaces
#define R_inPVS ref_R_inPVS
#define R_TransformDlights ref_R_TransformDlights
#define R_DlightBmodel ref_R_DlightBmodel
#define R_SetupEntityLighting ref_R_SetupEntityLighting
#define R_LightForPoint ref_R_LightForPoint
int ref_R_DlightBmodel( bmodel_t *bmodel );
byte *CM_ClusterPVS( int cluster );
#include "../code/renderer/tr_world.c"
#include "../code/renderer/tr_light.c"

trGlobals_t		tr;
refimport_t		ri;

static cvar_t cvars[11];
cvar_t *r_nocull = &cvars[0], *r_nocurves = &cvars[1], *r_facePlaneCull = &cvars[2], *r_drawworld = &cvars[3], *r_lockpvs = &cvars[4],
	*r_novis = &cvars[5], *r_showcluster = &cvars[6], *r_ambientScale = &cvars[7], *r_directedScale = &cvars[8], *r_debugLight = &cvars[9];
void u_cvar( int i, float value ) { cvars[i].value = value; cvars[i].integer = (int)value; }

static char log_buf[1 << 18];
static size_t log_len;
static int quiet;

static void logf_( const char *fmt, ... ) {
	va_list ap;
	int n;
	if ( quiet || sizeof( log_buf ) - log_len < 4096 ) {
		return;
	}
	va_start( ap, fmt );
	n = vsnprintf( log_buf + log_len, 4096, fmt, ap );
	va_end( ap );
	log_len += n < 4096 ? n : 4095;
}
const char *u_log( size_t *len ) { *len = log_len; return log_buf; }
void u_quiet( int on ) { quiet = on; }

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
int u_run( void (*f)( void * ), void *arg ) {
	log_len = 0;
	if ( setjmp( drop ) ) {
		return 1;
	}
	f( arg );
	return 0;
}

/* any of the three, but the same for the same thing */
static int cull( const char *what, const void *p, size_t size ) {
	const byte *b = p;
	uint32_t h = 2166136261u;
	int r;
	while ( size-- ) {
		h = ( h ^ *b++ ) * 16777619u;
	}
	r = ( h >> 8 ) % 3;
	logf_( "%s %x: %d\n", what, h, r );
	return r;
}
int R_CullLocalBox( vec3_t bounds[2] ) { return cull( "box", bounds, 24 ); }
int R_CullPointAndRadius( vec3_t p, float r ) { float v[4] = { p[0], p[1], p[2], r }; return cull( "sphere", v, 16 ); }
int R_CullLocalPointAndRadius( vec3_t p, float r ) { float v[4] = { p[0], p[1], p[2], r + 1 }; return cull( "local sphere", v, 16 ); }

void R_AddDrawSurf( surfaceType_t *surface, shader_t *shader, int fogIndex, int dlightMap ) {
	logf_( "add %d %p %p fog %d light %d entity %d\n", *surface, (void *)surface, (void *)shader, fogIndex, dlightMap, tr.shiftedEntityNum );
}
model_t	u_model;
model_t *R_GetModelByHandle( qhandle_t h ) { logf_( "model %d\n", h ); return &u_model; }

/* as the collision model's */
byte	*u_vis;
int		u_vis_bytes;
byte *CM_ClusterPVS( int cluster ) {
	return cluster < 0 ? u_vis : u_vis + cluster * u_vis_bytes;
}

void u_init( void ) {
	int i;
	ri.Printf = stub_Printf;
	ri.Error = stub_Error;
	for ( i = 0; i < FUNCTABLE_SIZE; i++ ) {	/* as R_Init */
		tr.sinTable[i] = sin( DEG2RAD( i * 360.0f / ( (float)( FUNCTABLE_SIZE - 1 ) ) ) );
	}
}

void u_sizes( size_t out[8] ) {
	out[0] = sizeof( trGlobals_t ); out[1] = sizeof( world_t ); out[2] = sizeof( trRefEntity_t ); out[3] = sizeof( mnode_t );
	out[4] = sizeof( msurface_t ); out[5] = sizeof( dlight_t ); out[6] = sizeof( bmodel_t ); out[7] = sizeof( srfTriangles_t );
}
