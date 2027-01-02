/* What src/render/shade.zig, surface.zig and still.zig need of the renderer
 * and the engine, for src/render/still_test.zig, which has its own Draw and
 * StoreMap.  Messages go to stderr: stdout is the test runner's. */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include "../code/renderer/tr_local.h"

trGlobals_t		tr;
backEndState_t	backEnd;
glconfig_t		glConfig;
refimport_t		ri;
rhiApi_t		rhi;

static cvar_t cvars[25];
cvar_t *r_lightmap = &cvars[0], *r_vertexLight = &cvars[1], *r_uiFullScreen = &cvars[2], *r_dlightBacks = &cvars[3],
	*r_showtris = &cvars[4], *r_shownormals = &cvars[5], *r_debugSort = &cvars[6], *r_dlightMode = &cvars[7],
	*r_dlightBrightness = &cvars[8], *r_softSmoke = &cvars[9], *r_modelLight = &cvars[10], *r_plantSway = &cvars[11],
	*r_mapOnCard = &cvars[12], *r_lodCurveError = &cvars[13], *r_railWidth = &cvars[14], *r_railCoreWidth = &cvars[15],
	*r_railSegmentLength = &cvars[16], *r_flares = &cvars[17], *r_curveDetail = &cvars[18],
	*r_textureDetail = &cvars[19], *r_relief = &cvars[22], *r_smoothModels = &cvars[20],
	*r_playerShadows = &cvars[21], *r_mergeLayers = &cvars[23], *r_modelsOnCard = &cvars[24];

static void fail( const char *fmt, va_list ap ) {
	vfprintf( stderr, fmt, ap );
	fputc( '\n', stderr );
	abort();
}
static void QDECL stub_Error( int level, const char *fmt, ... ) { va_list ap; (void)level; va_start( ap, fmt ); fail( fmt, ap ); }
void QDECL Com_Error( int level, const char *fmt, ... ) { va_list ap; (void)level; va_start( ap, fmt ); fail( fmt, ap ); }
static void QDECL stub_Printf( int level, const char *fmt, ... ) { (void)level; (void)fmt; }
void QDECL Com_Printf( const char *fmt, ... ) { (void)fmt; }

static model_t model;
model_t *R_GetModelByHandle( qhandle_t h ) { model.type = h ? MOD_MESH : MOD_BRUSH; return &model; }
float R_FogFactor( float s, float t ) { float f = s * 8 * t; return f > 0 ? ( f < 1 ? f : 1 ) : 0; }
void RB_ShadowTessEnd( void ) {}
void RB_ProjectionShadowDeform( void ) {}
void RB_DrawDebugLines( int n, const vec4_t *xyz, const float color[4], unsigned long bits ) { (void)n; (void)xyz; (void)color; (void)bits; }
void RB_AddFlare( void *surface, int fog, vec3_t point, vec3_t color, vec3_t normal ) { (void)surface; (void)fog; (void)point; (void)color; (void)normal; }

void t_init( void ) {
	int i;
	ri.Error = stub_Error;
	ri.Printf = stub_Printf;
	for ( i = 0; i < FUNCTABLE_SIZE; i++ ) {
		tr.sinTable[i] = sin( DEG2RAD( i * 360.0f / ( (float)( FUNCTABLE_SIZE - 1 ) ) ) );
	}
}
