/* The reference and the stubs of src/render/backend_test.zig: the original
 * code/renderer/tr_backend.c and tr_rhi_gpu.c (what they export renamed ref_*;
 * faults fixed there: 2D pictures after a view or before a cinematic, sizes
 * that aren't a power of two, colours that don't fit), and what they and
 * src/render/backend.zig and rhi.zig need of the renderer and of gpu.zig.
 * The state (backEnd, backEndData, rhi) is the Zig's, for both.  What the
 * stubs are given, with what it points to, goes to a log. */
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../code/renderer/tr_local.h"
#include "../code/renderer/tr_gpu.h"

#define RB_BeginDrawingView ref_RB_BeginDrawingView
#define RB_RenderDrawSurfList ref_RB_RenderDrawSurfList
#define RB_SetGL2D ref_RB_SetGL2D
#define RE_StretchRaw ref_RE_StretchRaw
#define RE_UploadCinematic ref_RE_UploadCinematic
#define RB_SetColor ref_RB_SetColor
#define RB_StretchPic ref_RB_StretchPic
#define RB_DrawSurfs ref_RB_DrawSurfs
#define RB_DrawBuffer ref_RB_DrawBuffer
#define RB_DrawDebugLines ref_RB_DrawDebugLines
#define RB_ShowImages ref_RB_ShowImages
#define RB_SwapBuffers ref_RB_SwapBuffers
#define RB_ExecuteRenderCommands ref_RB_ExecuteRenderCommands
#define RB_RenderThread ref_RB_RenderThread
#define RHI_InitGPU ref_RHI_InitGPU
#define RHI_PrintStats ref_RHI_PrintStats
#define rhiCallCount ref_rhiCallCount
#define rhiDrawCount ref_rhiDrawCount
/* defined in the Zig */
#define backEndData_t extern backEndData_t
#define backEndState_t extern backEndState_t
#define rhiApi_t extern rhiApi_t
#include "../code/renderer/tr_backend.c"
#include "../code/renderer/tr_rhi_gpu.c"
#undef backEndData_t
#undef backEndState_t
#undef rhiApi_t
#undef RHI_InitGPU
#undef RHI_PrintStats

trGlobals_t			tr;
refimport_t			ri;
glconfig_t			glConfig;
shaderCommands_t	tess;
volatile qboolean	renderThreadActive;
int					u_ref;

static cvar_t cvars[20];
cvar_t *r_compressTextures = &cvars[19], *r_shadows = &cvars[0], *r_fastsky = &cvars[1], *r_speeds = &cvars[2], *r_clear = &cvars[3], *r_showImages = &cvars[4],
	*r_smp = &cvars[5], *r_offsetFactor = &cvars[6], *r_offsetUnits = &cvars[7], *r_edgeAA = &cvars[8], *r_bloom = &cvars[9], *r_bloomThreshold = &cvars[10], *r_ssao = &cvars[11], *r_ssaoRadius = &cvars[12], *r_gunScale = &cvars[13], *r_softSmoke = &cvars[14], *r_playerShadows = &cvars[15], *r_sharpen = &cvars[16], *r_sunShafts = &cvars[17], *r_shine = &cvars[18];
void u_cvar( int i, float value ) { cvars[i].value = value; cvars[i].integer = (int)value; }

static backEndData_t buffers[SMP_FRAMES];
static char log_buf[1 << 20];
static size_t log_len;
static int quiet, clock_ms;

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

/* NaN is the same whichever it is, as the sign of one is the compiler's */
static unsigned hash( const void *p, size_t size ) {
	const byte *b = p;
	uint32_t h = 2166136261u, v;
	if ( quiet || !p ) {
		return 0;
	}
	for ( ; size >= 4 ; size -= 4, b += 4 ) {
		memcpy( &v, b, 4 );
		if ( ( v & 0x7fffffff ) > 0x7f800000 ) {
			v = 0x7fc00000;
		}
		h = ( h ^ v ) * 16777619u;
		h ^= h >> 15;
	}
	while ( size-- ) {
		h = ( h ^ *b++ ) * 16777619u;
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
static int stub_Milliseconds( void ) { return clock_ms += 7; }
void QDECL Com_Error( int level, const char *fmt, ... ) { (void)level; (void)fmt; logf_( "Com_Error\n" ); longjmp( drop, 1 ); }
void QDECL Com_Printf( const char *fmt, ... ) { (void)fmt; logf_( "Com_Printf\n" ); }

int u_run( void (*f)( void * ), void *arg ) {
	if ( setjmp( drop ) ) {
		return 1;
	}
	f( arg );
	return 0;
}

/* a side starts: what both share is as it was for the other */
void u_start( int ref ) {
	int i;
	u_ref = ref;
	log_len = 0;
	clock_ms = 1000;
	renderThreadActive = qfalse;
	memset( &tr, 0, sizeof( tr ) );
	memset( &backEnd, 0, sizeof( backEnd ) );
	memset( &glConfig, 0, sizeof( glConfig ) );
	memset( &tess, 0, sizeof( tess ) );
	for ( i = 0; i < SMP_FRAMES; i++ ) {
		backEndData[i] = &buffers[i];
	}
	ri.Printf = stub_Printf;
	ri.Error = stub_Error;
	ri.Milliseconds = stub_Milliseconds;
	if ( ref ) {
		ref_RHI_InitGPU();
	} else {
		RHI_InitGPU();
	}
}
void u_state( void ) {
	logf_( "backEnd %x smpFrame %d msec %d color %x 2D %d hyper %d images %x\n", hash( &backEnd, sizeof( backEnd ) ), backEnd.smpFrame, backEnd.pc.msec,
		*(unsigned *)backEnd.color2D, backEnd.projection2D, backEnd.isHyperspace, tr.numImages ? hash( tr.images[0], tr.numImages * sizeof( image_t ) ) : 0 );
}

/* ---- the renderer ---- */

/* what a batch is drawn with: anything */
#define U_SHADERS 8
unsigned long	u_state_bits[U_SHADERS];
rhiDraw_t		u_draws[U_SHADERS];
shader_t		u_shaders[U_SHADERS];

void RB_BeginSurface( shader_t *shader, int fogNum ) {
	logf_( "begin %d fog %d time %g\n", (int)( shader - u_shaders ), fogNum, backEnd.refdef.floatTime );
	tess.shader = shader;
	tess.fogNum = fogNum;
	tess.numIndexes = tess.numVertexes = 0;
	tess.shaderTime = backEnd.refdef.floatTime - shader->timeOffset;
}
static const char *entity( const trRefEntity_t *e ) {
	static char s[32];
	if ( e == &tr.worldEntity ) return "world";
	if ( e == &backEnd.entity2D ) return "2D";
	snprintf( s, sizeof( s ), "%d", (int)( e - backEnd.refdef.entities ) );
	return s;
}
void RB_EndSurface( void ) {
	rhiDraw_t d;
	int k = (int)( tess.shader - u_shaders );
	logf_( "end %d fog %d time %g/%g entity %s or %x: %d verts %x %x %x %d indexes %x\n", k, tess.fogNum, tess.shaderTime, backEnd.refdef.floatTime,
		entity( backEnd.currentEntity ), hash( &backEnd.or, sizeof( backEnd.or ) ),
		tess.numVertexes, hash( tess.xyz, tess.numVertexes * 16 ), hash( tess.texCoords, tess.numVertexes * 16 ), hash( tess.vertexColors, tess.numVertexes * 4 ),
		tess.numIndexes, hash( tess.indexes, tess.numIndexes * sizeof( glIndex_t ) ) );
	if ( tess.numIndexes ) {
		if ( k % 4 == 3 ) { // the sky's
			backEnd.skyRenderedThisView = qtrue;
		}
		d = u_draws[k];
		d.numVertexes = tess.numVertexes;
		d.numIndexes = tess.numIndexes;
		d.indexes = tess.indexes;
		d.xyz = tess.xyz[0];
		d.xyzStride = 16;
		d.colors = k & 1 ? tess.vertexColors[0] : NULL;
		d.st[0] = tess.texCoords[0][0];
		d.stStride[0] = 16;
		d.st[1] = tess.texCoords[0][1];
		d.stStride[1] = 16;
		rhi.Draw( &d );
	}
	tess.numIndexes = 0;
}
void RB_CheckOverflow( int verts, int indexes ) {
	if ( tess.numVertexes + verts < SHADER_MAX_VERTEXES && tess.numIndexes + indexes < SHADER_MAX_INDEXES ) {
		return;
	}
	logf_( "overflow %d %d\n", verts, indexes );
	RB_EndSurface();
	RB_BeginSurface( tess.shader, tess.fogNum );
}
static void add_surface( void *surface ) {
	int i, n = *(surfaceType_t *)surface;
	logf_( "surface %d entity %s time %g\n", n, entity( backEnd.currentEntity ), tess.shaderTime );
	RB_CheckOverflow( 3, 3 );
	for ( i = 0; i < 3; i++ ) {
		tess.xyz[tess.numVertexes][0] = n + i;
		tess.xyz[tess.numVertexes][1] = backEnd.or.origin[0];
		tess.xyz[tess.numVertexes][2] = backEnd.or.origin[1];
		tess.indexes[tess.numIndexes++] = tess.numVertexes++;
	}
}
void (*rb_surfaceTable[SF_NUM_SURFACE_TYPES])( void * ) = { add_surface, add_surface, add_surface, add_surface, add_surface, add_surface, add_surface };

void R_DecomposeSort( unsigned sort, int *entityNum, shader_t **shader, int *fogNum, int *dlightMap ) {
	*entityNum = ( sort >> 8 ) & 1023;
	*shader = &u_shaders[( sort >> 4 ) & 7];
	*fogNum = ( sort >> 2 ) & 3;
	*dlightMap = sort & 3;
}
void R_RotateForEntity( const trRefEntity_t *ent, const viewParms_t *view, orientationr_t *or ) {
	int i;
	logf_( "rotate %s\n", entity( ent ) );
	for ( i = 0; i < 16; i++ ) {
		or->modelMatrix[i] = view->world.modelMatrix[i] + ent->e.origin[i % 3];
	}
	VectorCopy( ent->e.origin, or->origin );
}
void R_TransformDlights( int count, dlight_t *dl, orientationr_t *or ) { logf_( "lights %d %x %x\n", count, hash( dl, count * sizeof( *dl ) ), hash( or, sizeof( *or ) ) ); }
void RB_ShadowFinish( void ) { logf_( "shadows, entity %s\n", entity( backEnd.currentEntity ) ); }
int u_flares;
void RB_RenderFlares( void ) {
	rhiDepthTest_t p[200];
	qboolean v[200];
	int i;
	logf_( "flares %d\n", u_flares );
	if ( !u_flares ) {
		return;
	}
	for ( i = 0; i < u_flares; i++ ) {
		p[i].x = i * 3;
		p[i].y = u_flares - i;
		p[i].depth = i / 200.0f;
		p[i].id = i * 7 + 1;
	}
	rhi.TestDepth( u_flares, p, v );
	logf_( "visible %x\n", hash( v, u_flares * sizeof( v[0] ) ) );
}
void R_SyncRenderThread( void ) { logf_( "sync\n" ); }
void GLimp_EndFrame( void ) { logf_( "end of frame, batch %d, 2D %d\n", tess.numIndexes, backEnd.projection2D ); }
const void *u_lists[4];
static int next_list;
void u_wake( void ) { next_list = 0; }
void *GLimp_RendererSleep( void ) { logf_( "sleep, active %d\n", renderThreadActive ); return (void *)u_lists[next_list++]; }
const void *RB_TakeScreenshotCmd( const void *data ) { logf_( "screenshot %x active %d\n", hash( data, sizeof( screenshotCommand_t ) ), renderThreadActive ); return (const screenshotCommand_t *)data + 1; }
const void *RB_TakeVideoFrameCmd( const void *data ) { logf_( "video %x\n", hash( data, sizeof( videoFrameCommand_t ) ) ); return (const videoFrameCommand_t *)data + 1; }

/* ---- gpu.zig ---- */

void UrtGpu_Configure( const gpuConfig_t *cfg ) { logf_( "configure %g %g\n", cfg->offsetFactor, cfg->offsetUnits ); }
void UrtGpu_SetViewport( int x, int y, int w, int h ) { logf_( "viewport %d %d %d %d\n", x, y, w, h ); }
float u_projection[16], u_scaled[16];
static qboolean is_near;
void UrtGpu_SetProjection( const float *m ) { logf_( "projection %x\n", hash( m, 64 ) ); memcpy( is_near ? u_scaled : u_projection, m, 64 ); }
void UrtGpu_SetModelView( const float *m ) { logf_( "modelview %x\n", hash( m, 64 ) ); }
void UrtGpu_SetDepthRange( float zNear, float zFar ) { logf_( "depth range %a %a\n", zNear, zFar ); is_near = zFar < 1; }
void UrtGpu_SetClipPlane( const double *p ) {
	if ( p ) {
		logf_( "clip %a %a %a %a\n", p[0], p[1], p[2], p[3] );
	} else {
		logf_( "no clip\n" );
	}
}
void UrtGpu_Clear( int bits, const float *c ) { logf_( "clear %d %a %a %a %a\n", bits, c[0], c[1], c[2], c[3] ); }
void UrtGpu_ReadPixels( int x, int y, int w, int h, int components, unsigned char *out ) { logf_( "read %d %d %d %d %d\n", x, y, w, h, components ); out[0] = 1; }
/* only what a pipeline is made of */
static void prepared( const char *what, const gpuDraw_t *d ) {
	logf_( "%s blend %d %d %d depth %d %d %d line %d %d stencil %d cull %d offset %d alpha %d fades %d\n", what, d->blend, d->srcBlend, d->dstBlend, d->depthTest, d->depthWrite,
		d->depthEqual, d->lineMode, d->lineList, d->stencil, d->cull, d->polygonOffset, d->alphaTest, d->soft > 0 );
}
int UrtGpu_StoreMap( int count, const void *vertexes ) { logf_( "store %d %x\n", count, vertexes ? hash( vertexes, count * 32 ) : 0 ); return count != 3; }
int UrtGpu_StoreModels( int count, const void *vertexes ) { logf_( "store models %d %x\n", count, vertexes ? hash( vertexes, count * 32 ) : 0 ); return count != 3; }
void UrtGpu_Prepare( const gpuDraw_t *d ) { prepared( "state", d ); }
void UrtGpu_PrepareClear( int bits ) { logf_( "clear state %d\n", bits ); }
void UrtGpu_PrepareEffects( int effects ) { logf_( "effects %d\n", effects ); }
void UrtGpu_Draw( const gpuDraw_t *d ) {
	int i;
	prepared( "state", d );
	logf_( "draw blend %d %d %d depth %d %d %d line %d %d stencil %d cull %d offset %d env %d alpha %d\n", d->blend, d->srcBlend, d->dstBlend, d->depthTest, d->depthWrite,
		d->depthEqual, d->lineMode, d->lineList, d->stencil, d->cull, d->polygonOffset, d->texEnv, d->alphaTest );
	logf_( " %d verts %d %x colors %x color %x %d indexes %x\n", d->numVertexes, d->xyzStride, hash( d->xyz, d->numVertexes > 0 ? d->numVertexes * d->xyzStride : 0 ),
		d->colors ? hash( d->colors, d->numVertexes * 4 ) : 1, hash( d->color, 16 ), d->numIndexes, hash( d->indexes, d->numIndexes > 0 ? d->numIndexes * 4 : 0 ) );
	if ( d->stored ) logf_( " stored from %d (%d)\n", d->storedFirst, d->stored );
	logf_( " same indexes %u normals %d light %x\n", d->sameIndexes, d->normals ? (int)d->normals[0] : -1, d->modelLight ? hash( d->modelLight, sizeof( *d->modelLight ) ) : 1 );
	logf_( " light %x soft %g map %d shadow %d entity %d %d shine %g %g\n", hash( d->light, 16 ), d->soft, d->map, d->shadow, d->entity, d->entityIndexes, d->shine[0], d->shine[1] );
	for ( i = 0; i < 2; i++ ) {
		logf_( " texture %d stride %d %x\n", d->tex[i], d->stStride[i], d->st[i] && d->numVertexes > 0 ? hash( d->st[i], ( d->numVertexes - 1 ) * d->stStride[i] + 8 ) : 1 );
	}
}
/* r_supersample below 1 */
static int draws_small;
void s_draws_small( int on ) { draws_small = on; }
int UrtGpu_EnterSmall( void ) {
	if ( draws_small ) {
		logf_( "small\n" );
	}
	return draws_small;
}
void UrtGpu_Enlarge( int x, int y, int w, int h ) { logf_( "enlarge %d %d %d %d\n", x, y, w, h ); }
void UrtGpu_Smooth( int mode, int x, int y, int w, int h ) { logf_( "smooth %d %d %d %d %d\n", mode, x, y, w, h ); }
void UrtGpu_Sharpen( int x, int y, int w, int h, float amount ) { logf_( "sharpen %d %d %d %d %g\n", x, y, w, h, amount ); }
void UrtGpu_Bloom( int x, int y, int w, int h, float strength, float threshold ) { logf_( "bloom %d %d %d %d %g %g\n", x, y, w, h, strength, threshold ); }
static float same_nan( float x ) { return x != x ? 999 : x; } // whatever its sign
void UrtGpu_Shafts( int x, int y, int w, int h, const float sun[3], const float slope[2], const gpuCamera_t *camera, float strength ) {
	const float none[3] = { 0, 0, 0 };
	if ( !sun ) {
		sun = none;
	}
	logf_( "shafts %d %d %d %d sun %g %g %g slope %g %g strength %g\n", x, y, w, h, same_nan( sun[0] ), same_nan( sun[1] ), same_nan( sun[2] ),
		same_nan( slope[0] ), same_nan( slope[1] ), strength );
	logf_( " camera %x %x %d\n", hash( camera->axis, sizeof( camera->axis ) ), hash( camera->origin, sizeof( camera->origin ) ), camera->time );
}
int UrtGpu_ShadowOf( int entity, int shadow, const int *sizes, int count ) {
	logf_( "shadow of %d %d %x\n", entity, shadow, hash( sizes, count * sizeof( *sizes ) ) );
	return entity & 2; /* not only 0 and 1 */
}
void UrtGpu_Shadows( int count, const gpuShadow_t *list ) { logf_( "shadows %d %x\n", count, hash( list, count * sizeof( *list ) ) ); }
void RB_PlayerShadows( void ) {
	gpuShadow_t s;
	memset( &s, 0, sizeof( s ) );
	s.x = backEnd.viewParms.viewportX;
	logf_( "player shadows\n" );
	rhi.Shadows( 1, &s );
}
void UrtGpu_Occlude( int x, int y, int w, int h, float strength, float radius, int soft, float shine ) { logf_( "occlude %d %d %d %d %g %g soft %d\n reflect %g\n", x, y, w, h, strength, radius, soft, shine ); }
void UrtGpu_TestDepth( int count, const gpuDepthTest_t *points, int *visible ) {
	int i;
	logf_( "test %d %x\n", count, hash( points, count * sizeof( *points ) ) );
	for ( i = 0; i < count; i++ ) {
		visible[i] = ( points[i].x % 5 ) * 2;	/* not 0 is seen */
	}
}
void UrtGpu_ImageBlocks( int on ) { (void)on; }	/* (tr_rhi_gpu.c hasn't it) */
void UrtGpu_ImageLevel( int texnum, int mipmapped, int level, int rgbOnly, int w, int h, const unsigned char *rgba ) { logf_( "image %d mip %d level %d rgb %d %d x %d %d\n", texnum, mipmapped, level, rgbOnly, w, h, rgba ? rgba[0] : -1 ); }
void UrtGpu_ImageSubLevel( int texnum, int rgbOnly, int w, int h, const unsigned char *rgba ) { logf_( "sub image %d rgb %d %d x %d %d\n", texnum, rgbOnly, w, h, rgba ? rgba[0] : -1 ); }
void UrtGpu_ImageFilter( int texnum, int min, int mag, int aniso ) { logf_( "filter %d %d %d %d\n", texnum, min, mag, aniso ); }
void UrtGpu_ImageWrap( int texnum, int clamp ) { logf_( "wrap %d %d\n", texnum, clamp ); }
void UrtGpu_DeleteAllImages( void ) { logf_( "delete images\n" ); }

void u_sizes( size_t out[8] ) {
	out[0] = sizeof( trGlobals_t ); out[1] = sizeof( backEndState_t ); out[2] = sizeof( drawSurfsCommand_t ); out[3] = sizeof( stretchPicCommand_t );
	out[4] = sizeof( gpuDraw_t ); out[5] = sizeof( rhiDraw_t ); out[6] = sizeof( rhiApi_t ); out[7] = sizeof( shaderCommands_t );
}
