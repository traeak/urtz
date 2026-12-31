/* The reference and the stubs of src/render/sky_test.zig: the original
 * code/renderer/tr_sky.c, tr_flares.c and tr_shadows.c (what they export
 * renamed ref_*; faults fixed there: clouds once for each stage, huge skies,
 * the sun's alpha, the depth of flares and those that are too bright), and
 * what they and the Zig need of the renderer.  What the stubs are given goes to
 * a log.  The batch has other leftovers for each side, so what is read of it
 * without having been written makes a difference. */
#include <math.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../code/renderer/tr_local.h"

#define RB_ClipSkyPolygons ref_RB_ClipSkyPolygons
#define R_BuildCloudData ref_R_BuildCloudData
#define R_InitSkyTexCoords ref_R_InitSkyTexCoords
#define RB_DrawSun ref_RB_DrawSun
#define RB_StageIteratorSky ref_RB_StageIteratorSky
#define R_ClearFlares ref_R_ClearFlares
#define RB_AddFlare ref_RB_AddFlare
#define RB_AddDlightFlares ref_RB_AddDlightFlares
#define RB_RenderFlares ref_RB_RenderFlares
#define RB_ShadowTessEnd ref_RB_ShadowTessEnd
#define RB_ShadowFinish ref_RB_ShadowFinish
#define RB_ProjectionShadowDeform ref_RB_ProjectionShadowDeform
#include "../code/renderer/tr_sky.c"
#include "../code/renderer/tr_flares.c"
#include "../code/renderer/tr_shadows.c"

trGlobals_t			tr;
refimport_t			ri;
glconfig_t			glConfig;
shaderCommands_t	tess;
backEndState_t		backEnd;
rhiApi_t			rhi;

static cvar_t cvars[8];
cvar_t *r_flares = &cvars[0], *r_flareSize = &cvars[1], *r_flareFade = &cvars[2], *r_flareCoeff = &cvars[3], *r_fastsky = &cvars[4],
	*r_showsky = &cvars[5], *r_drawSun = &cvars[6], *r_shadows = &cvars[7];
void u_cvar( int i, float value ) { cvars[i].value = value; cvars[i].integer = (int)value; cvars[i].modified = qtrue; }

static char log_buf[1 << 20];
static size_t log_len;
static int quiet;
static int testing_c;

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
void QDECL Com_Error( int level, const char *fmt, ... ) { (void)level; (void)fmt; logf_( "Com_Error\n" ); longjmp( drop, 1 ); }
void QDECL Com_Printf( const char *fmt, ... ) { (void)fmt; logf_( "Com_Printf\n" ); }

int u_run( void (*f)( void * ), void *arg ) {
	if ( setjmp( drop ) ) {
		return 1;
	}
	f( arg );
	return 0;
}

/* leftovers in the batch, other ones for each side */
static unsigned junk;
static unsigned next_junk( void ) { junk ^= junk << 13; junk ^= junk >> 17; junk ^= junk << 5; return junk; }
void u_junk( void ) {
	int i;
	if ( quiet ) {
		return;
	}
	for ( i = 0; i < 64; i++ ) {
		tess.xyz[i][0] = (float)next_junk();
		tess.xyz[i][1] = (float)next_junk();
		tess.xyz[i][2] = (float)next_junk();
		tess.xyz[i][3] = (float)next_junk();
		tess.texCoords[i][0][0] = (float)next_junk();
		tess.texCoords[i][0][1] = (float)next_junk();
		*(unsigned *)tess.vertexColors[i] = next_junk();
		tess.indexes[i] = next_junk() & 63;
	}
}

/* ---- the renderer ---- */

static unsigned xyz_hash( const float *xyz, int stride, int n ) {
	unsigned h = 0;
	int i;
	for ( i = 0; i < n; i++, xyz = (const float *)( (const byte *)xyz + stride ) ) {
		h = h * 16777619u ^ hash( xyz, 12 );
	}
	return h;
}
static unsigned st_hash( int n ) {
	unsigned h = 0;
	int i;
	for ( i = 0; i < n; i++ ) {
		h = h * 16777619u ^ hash( tess.texCoords[i][0], 8 );
	}
	return h;
}

static const char *which;
void RB_BeginSurface( shader_t *shader, int fogNum ) {
	u_junk();
	which = shader == tr.sunShader ? "sun" : shader == tr.flareShader ? "flare" : "?";
	tess.shader = shader;
	tess.fogNum = fogNum;
	tess.numIndexes = tess.numVertexes = 0;
}
void RB_EndSurface( void ) {
	logf_( "%s fog %d: %d verts %x %x %x %d indexes %x color %d %d %d %d\n", which, tess.fogNum, tess.numVertexes, xyz_hash( tess.xyz[0], 16, tess.numVertexes ),
		st_hash( tess.numVertexes ), hash( tess.vertexColors, tess.numVertexes * 4 ), tess.numIndexes, hash( tess.indexes, tess.numIndexes * sizeof( glIndex_t ) ),
		tess.vertexColors[0][0], tess.vertexColors[0][1], tess.vertexColors[0][2], tess.vertexColors[0][3] );
	tess.numIndexes = 0;
}
void RB_StageIteratorGeneric( void ) {
	logf_( "clouds: %d verts %x %x %d indexes %x\n", tess.numVertexes, xyz_hash( tess.xyz[0], 16, tess.numVertexes ), st_hash( tess.numVertexes ),
		tess.numIndexes, hash( tess.indexes, tess.numIndexes * sizeof( glIndex_t ) ) );
}
void RB_CalcModulateColorsByFog( unsigned char *colors ) {
	unsigned h = hash( tess.xyz[0], 12 );
	logf_( "fog %d of %d %x\n", tess.fogNum, tess.numVertexes, h );
	if ( tess.fogNum == 2 ) {
		colors[0] = h % 3 ? h : 0;
		colors[1] = h % 3 ? h >> 8 : 0;
		colors[2] = h % 3 ? h >> 16 : 0;
	}
}
/* as common.c and src/qcommon/common.zig have it */
float Q_acos( float c ) {
	float angle = acos( c );
	return angle > M_PI || angle < -M_PI ? (float)M_PI : angle;
}
/* as tr_main.c and src/render/main.zig have them */
void R_TransformModelToClip( const vec3_t src, const float *modelMatrix, const float *projectionMatrix, vec4_t eye, vec4_t dst ) {
	int i;
	for ( i = 0 ; i < 4 ; i++ ) {
		eye[i] = src[0] * modelMatrix[ i ] + src[1] * modelMatrix[ i + 4 ] + src[2] * modelMatrix[ i + 8 ] + modelMatrix[ i + 12 ];
	}
	for ( i = 0 ; i < 4 ; i++ ) {
		dst[i] = eye[0] * projectionMatrix[ i ] + eye[1] * projectionMatrix[ i + 4 ] + eye[2] * projectionMatrix[ i + 8 ] + eye[3] * projectionMatrix[ i + 12 ];
	}
}
void R_TransformClipToWindow( const vec4_t clip, const viewParms_t *view, vec4_t normalized, vec4_t window ) {
	normalized[0] = clip[0] / clip[3];
	normalized[1] = clip[1] / clip[3];
	normalized[2] = ( clip[2] + clip[3] ) / ( 2 * clip[3] );
	window[0] = (int) ( 0.5f * ( 1.0f + normalized[0] ) * view->viewportWidth + 0.5 );
	window[1] = (int) ( 0.5f * ( 1.0f + normalized[1] ) * view->viewportHeight + 0.5 );
	window[2] = normalized[2];
}
void myGlMultMatrix( const float *a, const float *b, float *out ) {
	int i, j;
	for ( i = 0 ; i < 4 ; i++ ) {
		for ( j = 0 ; j < 4 ; j++ ) {
			out[ i * 4 + j ] = a[ i * 4 ] * b[ j ] + a[ i * 4 + 1 ] * b[ 4 + j ] + a[ i * 4 + 2 ] * b[ 8 + j ] + a[ i * 4 + 3 ] * b[ 12 + j ];
		}
	}
}

/* ---- the seam ---- */

static void g_SetProjection( const float *m ) { logf_( "projection %x\n", hash( m, 64 ) ); }
static void g_SetModelView( const float *m ) { logf_( "modelview %x\n", hash( m, 64 ) ); }
static void g_SetDepthRange( float zNear, float zFar ) { logf_( "depth range %g %g\n", zNear, zFar ); }
static void g_SetClipPlane( const double *p ) { logf_( "clip %s\n", p ? "plane" : "none" ); }
static void g_Draw( const rhiDraw_t *d ) {
	logf_( "draw %d prim %d state %lx cull %d stencil %d offset %d image %d %d color %g %g %g %g colors %d\n", d->source, d->primitive, d->stateBits, d->cullType,
		d->stencil, d->polygonOffset, d->image[0] ? (int)d->image[0]->texnum : -1, d->image[1] != NULL, d->color[0], d->color[1], d->color[2], d->color[3], d->colors != NULL );
	logf_( " %d verts %d %x st %d %x %d indexes %x\n", d->numVertexes, d->xyzStride, xyz_hash( d->xyz, d->xyzStride, d->numVertexes ), d->stStride[0],
		d->st[0] ? hash( d->st[0], d->numVertexes * d->stStride[0] ) : 0, d->numIndexes, hash( d->indexes, d->numIndexes * sizeof( glIndex_t ) ) );
}
static void g_TestDepth( int count, const rhiDepthTest_t *points, qboolean *visible ) {
	int i, k;
	logf_( "test %d\n", count );
	for ( i = 0; i < count; i++ ) {
		/* (the C has no ids) */
		logf_( " %x\n", hash( &points[i], offsetof( rhiDepthTest_t, id ) ) );
		if ( !testing_c ) {
			for ( k = 0; k < i; k++ ) {
				if ( points[k].id == points[i].id ) {
					logf_( "the same id twice\n" );
				}
			}
		}
		/* for some frames each */
		visible[i] = ( ( points[i].x * 7 + points[i].y + backEnd.viewParms.frameCount / 4 ) & 3 ) != 0;
	}
}

/* a side starts */
void u_start( int ref, unsigned seed ) {
	log_len = 0;
	testing_c = ref;
	junk = ( seed * 2 + ref ) * 2654435761u | 1;
	memset( &tr, 0, sizeof( tr ) );
	memset( &backEnd, 0, sizeof( backEnd ) );
	memset( &glConfig, 0, sizeof( glConfig ) );
	memset( &tess, 0, sizeof( tess ) );
	ri.Printf = stub_Printf;
	ri.Error = stub_Error;
	rhi.SetProjection = g_SetProjection;
	rhi.SetModelView = g_SetModelView;
	rhi.SetDepthRange = g_SetDepthRange;
	rhi.SetClipPlane = g_SetClipPlane;
	rhi.Draw = g_Draw;
	rhi.TestDepth = g_TestDepth;
}
void u_state( void ) {
	logf_( "sky %d flares %d %d %d entity %d or %x zFar %g batch %x\n", backEnd.skyRenderedThisView, backEnd.pc.c_flareAdds, backEnd.pc.c_flareTests,
		backEnd.pc.c_flareRenders, backEnd.currentEntity == &tr.worldEntity, hash( &backEnd.or, sizeof( backEnd.or ) ), backEnd.viewParms.zFar,
		xyz_hash( tess.xyz[0], 16, tess.numVertexes ) );
}
