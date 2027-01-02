/* The reference and the stubs of src/render/surface_test.zig: the original
 * code/renderer/tr_surface.c (what it exports renamed ref_*; two faults fixed
 * there: the rails' room, the lights of what goes on in a new batch), and what it and
 * src/render/surface.zig need of the renderer.  Both sides fill the same
 * tess, which the test puts back between them.  What they draw, also a full
 * batch on the way, goes to a log. */
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "../code/renderer/tr_local.h"

/* the port's */
typedef void (*draw_t)( void * );
extern void (*rb_surfaceTable[SF_NUM_SURFACE_TYPES])( void * );
static draw_t port_surface( int type ) { return rb_surfaceTable[type]; }
static void port_quad( vec3_t o, vec3_t l, vec3_t u, byte *c, const float *st ) {
	if ( st ) {
		RB_AddQuadStampExt( o, l, u, c, st[0], st[1], st[2], st[3] );
	} else {
		RB_AddQuadStamp( o, l, u, c );
	}
}
static void port_overflow( int v, int i ) { RB_CheckOverflow( v, i ); }

#define RB_CheckOverflow ref_RB_CheckOverflow
#define RB_AddQuadStampExt ref_RB_AddQuadStampExt
#define RB_AddQuadStamp ref_RB_AddQuadStamp
#define rb_surfaceTable ref_rb_surfaceTable
void ref_RB_CheckOverflow( int verts, int indexes );
#include "../code/renderer/tr_surface.c"

trGlobals_t		tr;
backEndState_t	backEnd;
refimport_t		ri;
rhiApi_t		rhi;
shaderCommands_t tess;

static cvar_t cvars[14];
cvar_t *r_railWidth = &cvars[0], *r_railCoreWidth = &cvars[1], *r_railSegmentLength = &cvars[2], *r_lodCurveError = &cvars[3],
	*r_flares = &cvars[4], *r_curveDetail = &cvars[5], *r_plantSway = &cvars[6], /* 0 here: src/render/sway_test.zig tests it */
	*r_smoothModels = &cvars[7],
	/* 0: src/render/still_test.zig tests models on the card */
	*r_modelsOnCard = &cvars[8], *r_modelLight = &cvars[9], *r_mergeLayers = &cvars[10], *r_showtris = &cvars[11],
	*r_shownormals = &cvars[12], *r_lightmap = &cvars[13];
void RB_StageIteratorGeneric( void ) {}
void RB_StageIteratorVertexLitTexture( void ) {}
void u_cvar( int i, float value, int integer ) { cvars[i].value = value; cvars[i].integer = integer; }

/* ---- the log --------------------------------------------------------------- */

static char log_buf[1 << 20];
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

/* every NaN is the same: which one it is is up to the compiler */
static unsigned long long hash_floats( const void *p, int stride, int per, int n ) {
	uint64_t h = 14695981039346656037ull;
	int i, j;
	for ( i = 0; i < n; i++ ) {
		const float *f = (const float *)( (const byte *)p + (size_t)i * stride );
		for ( j = 0; j < per; j++ ) {
			unsigned bits;
			memcpy( &bits, &f[j], 4 );
			h = ( h ^ ( f[j] != f[j] ? 0x7fc00000 : bits ) ) * 1099511628211ull;
		}
	}
	return h;
}
static unsigned long long hash_words( const void *p, int n ) {
	const unsigned *w = p;
	uint64_t h = 14695981039346656037ull;
	while ( n-- > 0 ) {
		h = ( h ^ *w++ ) * 1099511628211ull;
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

/* ---- the rest of the renderer ---------------------------------------------- */

static int flushes;
/* as tr_shade.c's, but it only says what it was given */
void RB_EndSurface( void ) {
	int n = tess.numVertexes;
	flushes++;
	if ( tess.numIndexes == 0 ) {
		return;
	}
	if ( tess.indexes[SHADER_MAX_INDEXES - 1] != 0 || tess.xyz[SHADER_MAX_VERTEXES - 1][0] != 0 ) {
		logf_( "hit\n" );
	}
	if ( !quiet ) {
		logf_( "batch %d %d dlight %d xyz %llx normal %llx st %llx colors %llx bits %llx indexes %llx\n", n, tess.numIndexes, tess.dlightBits,
			hash_floats( tess.xyz, 16, 4, n ), hash_floats( tess.normal, 16, 4, n ), hash_floats( tess.texCoords, 16, 4, n ),
			hash_words( tess.vertexColors, n ), hash_words( tess.vertexDlightBits, n ), hash_words( tess.indexes, tess.numIndexes ) );
	}
	tess.numIndexes = 0;
}
void RB_BeginSurface( shader_t *shader, int fogNum ) {
	logf_( "begin %d fog %d\n", shader->index, fogNum );
	tess.numIndexes = 0;
	tess.numVertexes = 0;
	tess.shader = shader;
	tess.fogNum = fogNum;
	tess.dlightBits = 0;
}
static void stub_Draw( const rhiDraw_t *d ) {
	logf_( "draw %d %d %d state %lx cull %d offset %d verts %d indexes %d %llx xyz %d %llx color %g %g %g %g image %d %d st %d %d colors %d env %x\n",
		d->source, d->primitive, d->stencil, d->stateBits, d->cullType, d->polygonOffset, d->numVertexes, d->numIndexes,
		hash_words( d->indexes, d->numIndexes ), d->xyzStride, hash_floats( d->xyz, d->xyzStride, 4, d->numVertexes ),
		d->color[0], d->color[1], d->color[2], d->color[3], d->image[0] == tr.whiteImage, d->image[1] != NULL,
		d->st[0] != NULL, d->st[1] != NULL, d->colors != NULL, d->texEnv1 );
}
void RB_DrawDebugLines( int numLines, const vec4_t *xyz, const float color[4], unsigned long stateBits ) {
	logf_( "lines %d %llx %g %g %g %g %lx\n", numLines, hash_floats( xyz, 16, 4, numLines * 2 ), color[0], color[1], color[2], color[3], stateBits );
}
void RB_AddFlare( void *surface, int fogNum, vec3_t point, vec3_t color, vec3_t normal ) {
	srfFlare_t *f = surface;
	logf_( "flare fog %d %d %d %d\n", fogNum, point == f->origin, color == f->color, normal == f->normal );
}

/* ---- calls ----------------------------------------------------------------- */

void u_init( void ) {
	int i;
	ri.Printf = stub_Printf;
	ri.Error = stub_Error;
	rhi.Draw = stub_Draw;
	for ( i = 0; i < FUNCTABLE_SIZE; i++ ) {	/* as R_Init */
		tr.sinTable[i] = sin( DEG2RAD( i * 360.0f / ( (float)( FUNCTABLE_SIZE - 1 ) ) ) );
	}
}

/* each returns how many times the batch was drawn */
int u_surface( int ref, int type, void *surface ) {
	log_len = 0;
	flushes = 0;
	if ( !setjmp( drop ) ) {
		( ref ? ref_rb_surfaceTable[type] : port_surface( type ) )( surface );
	}
	return flushes;
}
int u_quad( int ref, vec3_t origin, vec3_t left, vec3_t up, byte *color, const float *st ) {
	log_len = 0;
	flushes = 0;
	if ( !setjmp( drop ) ) {
		if ( !ref ) {
			port_quad( origin, left, up, color, st );
		} else if ( st ) {
			RB_AddQuadStampExt( origin, left, up, color, st[0], st[1], st[2], st[3] );
		} else {
			RB_AddQuadStamp( origin, left, up, color );
		}
	}
	return flushes;
}
int u_overflow( int ref, int verts, int indexes ) {
	log_len = 0;
	flushes = 0;
	if ( !setjmp( drop ) ) {
		( ref ? RB_CheckOverflow : port_overflow )( verts, indexes );
	}
	return flushes;
}
const char *u_log( size_t *len ) { *len = log_len; return log_buf; }

/* the same surface many times into an empty batch, for its time */
void u_bench( int ref, int type, void *surface, int times ) {
	draw_t f = ref ? ref_rb_surfaceTable[type] : port_surface( type );
	quiet = 1;
	while ( times-- ) {
		tess.numVertexes = tess.numIndexes = 0;
		f( surface );
	}
	quiet = 0;
}

void u_sizes( size_t out[8] ) {
	out[0] = sizeof( shaderCommands_t ); out[1] = sizeof( backEndState_t ); out[2] = sizeof( srfGridMesh_t ); out[3] = sizeof( srfSurfaceFace_t );
	out[4] = sizeof( md3Surface_t ); out[5] = sizeof( drawVert_t ); out[6] = sizeof( refEntity_t ); out[7] = SF_NUM_SURFACE_TYPES;
}
