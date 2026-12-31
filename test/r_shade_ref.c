/* The reference and the stubs of src/render/shade_test.zig: the original
 * code/renderer/tr_shade.c and tr_shade_calc.c (what the port exports renamed
 * ref_*), and what they and src/render/shade.zig need of the renderer.  Both
 * sides work on the same tess (a common symbol here, the port's definition)
 * and backEnd, which the test puts back between them, and write what they
 * send below the seam to a log. */
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "../code/renderer/tr_local.h"

#define R_NoiseInit ref_R_NoiseInit
#define R_NoiseGet4f ref_R_NoiseGet4f
#include "../code/renderer/tr_noise.c"
#undef VAL
#undef INDEX
#undef LERP
#define RB_CalcModulateColorsByFog ref_RB_CalcModulateColorsByFog
void ref_RB_CalcModulateColorsByFog( unsigned char *colors );
#include "../code/renderer/tr_shade_calc.c"
#define RB_BeginSurface ref_RB_BeginSurface
#define RB_EndSurface ref_RB_EndSurface
#define RB_StageIteratorGeneric ref_RB_StageIteratorGeneric
#define RB_StageIteratorVertexLitTexture ref_RB_StageIteratorVertexLitTexture
#define RB_StageIteratorLightmappedMultitexture ref_RB_StageIteratorLightmappedMultitexture
#include "../code/renderer/tr_shade.c"
#undef RB_CalcModulateColorsByFog
#undef R_NoiseInit
#undef R_NoiseGet4f
#undef RB_BeginSurface
#undef RB_EndSurface
#undef RB_StageIteratorGeneric
#undef RB_StageIteratorVertexLitTexture
#undef RB_StageIteratorLightmappedMultitexture

trGlobals_t		tr;
backEndState_t	backEnd;
glconfig_t		glConfig;
refimport_t		ri;
rhiApi_t		rhi;

static cvar_t cvars[16];
cvar_t *r_lightmap = &cvars[0], *r_vertexLight = &cvars[1], *r_uiFullScreen = &cvars[2], *r_dlightBacks = &cvars[3],
	*r_showtris = &cvars[4], *r_shownormals = &cvars[5], *r_debugSort = &cvars[6], *r_dlightMode = &cvars[7], *r_dlightBrightness = &cvars[8], *r_softSmoke = &cvars[9], *r_modelLight = &cvars[10], *r_plantSway = &cvars[11], *r_mapOnCard = &cvars[12], *r_textureDetail = &cvars[13], *r_relief = &cvars[14], *r_mergeLayers = &cvars[15];
/* prepare.zig's */
static cvar_t more[10];
cvar_t *r_edgeAA = &more[0], *r_sharpen = &more[1], *r_bloom = &more[2], *r_sunShafts = &more[3], *r_ssao = &more[4], *r_ssaoRadius = &more[5],
	*r_playerShadows = &more[6], *r_shine = &more[7], *r_shadows = &more[8], *r_fastsky = &more[9];
void s_more( int i, float value ) { more[i].value = value; more[i].integer = value; }
void s_cvar( int i, int value ) { cvars[i].integer = value; }
void s_soft( float value ) { r_softSmoke->value = value; }
static model_t models[2];
model_t *R_GetModelByHandle( qhandle_t h ) { models[1].type = MOD_BRUSH; return &models[h & 1]; }
void s_brightness( float value ) { r_dlightBrightness->value = value; }

/* ---- the log --------------------------------------------------------------- */

static char log_buf[1 << 20];
static size_t log_len;
static int side, quiet;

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

static uint64_t hash_bytes( uint64_t h, const void *p, size_t n ) {
	const byte *b = p;
	while ( n-- ) {
		h = ( h ^ *b++ ) * 1099511628211ull;
	}
	return h;
}
/* every NaN is the same: which one it is is up to the compiler */
static uint64_t hash_floats( const void *p, int stride, int per, int n ) {
	uint64_t h = 14695981039346656037ull;
	int i, j;
	for ( i = 0; i < n; i++ ) {
		const float *f = (const float *)( (const byte *)p + (size_t)i * stride );
		for ( j = 0; j < per; j++ ) {
			unsigned bits;
			memcpy( &bits, &f[j], 4 );
			if ( f[j] != f[j] ) {
				bits = 0x7fc00000;
			}
			h = ( h ^ bits ) * 1099511628211ull;
		}
	}
	return h;
}
#define HASH( p, n ) (unsigned long long)hash_bytes( 14695981039346656037ull, p, n )
#define HASHF( p, stride, per, n ) (unsigned long long)hash_floats( p, stride, per, n )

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

static unsigned long long draws_seen;
static void stub_Draw( const rhiDraw_t *d ) {
	int i;
	if ( quiet ) {
		draws_seen += d->numIndexes;
		return;
	}
	logf_( "draw %d %d %d state %lx cull %d offset %d verts %d indexes %d %016llx xyz %d %016llx", d->source, d->primitive, d->stencil,
		d->stateBits, d->cullType, d->polygonOffset, d->numVertexes, d->numIndexes, HASH( d->indexes, d->numIndexes * sizeof( glIndex_t ) ),
		d->xyzStride, HASHF( d->xyz, d->xyzStride, 3, d->numVertexes ) );
	if ( d->colors ) {
		logf_( " colors %016llx", HASH( d->colors, d->numVertexes * 4 ) );
	}
	logf_( " color %g %g %g %g", d->color[0], d->color[1], d->color[2], d->color[3] );
	for ( i = 0; i < 2; i++ ) {
		logf_( " image %d", d->image[i] ? (int)d->image[i]->texnum : -1 );
		if ( d->st[i] ) {
			logf_( " st %016llx", HASHF( d->st[i], d->stStride[i], 2, d->numVertexes ) );
		}
	}
	logf_( " env %x light %g %g %g %g soft %a map %d shine %g %g\n", d->texEnv1, d->light[0], d->light[1], d->light[2], d->light[3], d->soft, d->map, d->shine[0], d->shine[1] );
}
static void stub_SetDepthRange( float a, float b ) { logf_( "range %g %g\n", a, b ); }
static e_status stub_Run( int handle ) { logf_( "run %d\n", handle ); return FMV_PLAY; }
static void stub_Upload( int handle ) { logf_( "upload %d\n", handle ); }

void RB_DrawDebugLines( int numLines, const vec4_t *xyz, const float color[4], unsigned long stateBits ) {
	logf_( "lines %d %016llx %g %g %g %g %lx\n", numLines, HASHF( xyz, 16, 4, numLines * 2 ), color[0], color[1], color[2], color[3], stateBits );
}
void RB_ShadowTessEnd( void ) { logf_( "shadow\n" ); }
void RB_ProjectionShadowDeform( void ) {
	int i;
	logf_( "projection shadow\n" );
	for ( i = 0; i < tess.numVertexes; i++ ) {
		tess.xyz[i][2] *= 0.5f;
	}
}
/* tr_image.c's has a table; this only has to depend on both */
float R_FogFactor( float s, float t ) {
	float f = s * 8 * t;
	return f > 0 ? ( f < 1 ? f : 1 ) : 0;
}

/* tr_surface.c's, which draw a full batch with the side under test */
void RB_CheckOverflow( int verts, int indexes ) {
	if ( tess.numVertexes + verts < SHADER_MAX_VERTEXES && tess.numIndexes + indexes < SHADER_MAX_INDEXES ) {
		return;
	}
	logf_( "overflow\n" );
	if ( side ) {
		ref_RB_EndSurface();
		ref_RB_BeginSurface( tess.shader, tess.fogNum );
	} else {
		RB_EndSurface();
		RB_BeginSurface( tess.shader, tess.fogNum );
	}
}
void RB_AddQuadStampExt( vec3_t origin, vec3_t left, vec3_t up, byte *color, float s1, float t1, float s2, float t2 ) {
	static const int corner[4][2] = { { 1, 1 }, { -1, 1 }, { -1, -1 }, { 1, -1 } };
	static const int order[6] = { 0, 1, 3, 3, 1, 2 };
	int i, k, ndx;
	byte rgba[4];
	memcpy( rgba, color, 4 );
	RB_CHECKOVERFLOW( 4, 6 );
	ndx = tess.numVertexes;
	for ( i = 0; i < 6; i++ ) {
		tess.indexes[tess.numIndexes + i] = ndx + order[i];
	}
	for ( i = 0; i < 4; i++ ) {
		for ( k = 0; k < 3; k++ ) {
			tess.xyz[ndx + i][k] = origin[k] + left[k] * corner[i][0] + up[k] * corner[i][1];
			tess.normal[ndx + i][k] = 0 - backEnd.viewParms.or.axis[0][k];
		}
		tess.texCoords[ndx + i][0][0] = tess.texCoords[ndx + i][1][0] = i == 0 || i == 3 ? s1 : s2;
		tess.texCoords[ndx + i][0][1] = tess.texCoords[ndx + i][1][1] = i < 2 ? t1 : t2;
		memcpy( tess.vertexColors[ndx + i], rgba, 4 );
	}
	tess.numVertexes += 4;
	tess.numIndexes += 6;
}
void RB_AddQuadStamp( vec3_t origin, vec3_t left, vec3_t up, byte *color ) {
	RB_AddQuadStampExt( origin, left, up, color, 0, 0, 1, 1 );
}

/* ---- calls ----------------------------------------------------------------- */

void s_init( void ) {
	int i;
	ri.Printf = stub_Printf;
	ri.Error = stub_Error;
	ri.CIN_RunCinematic = stub_Run;
	ri.CIN_UploadCinematic = stub_Upload;
	rhi.Draw = stub_Draw;
	rhi.SetDepthRange = stub_SetDepthRange;
	for ( i = 0; i < FUNCTABLE_SIZE; i++ ) {	/* as R_Init */
		tr.sinTable[i] = sin( DEG2RAD( i * 360.0f / ( (float)( FUNCTABLE_SIZE - 1 ) ) ) );
		tr.squareTable[i] = ( i < FUNCTABLE_SIZE / 2 ) ? 1.0f : -1.0f;
		tr.sawToothTable[i] = (float)i / FUNCTABLE_SIZE;
		tr.inverseSawToothTable[i] = 1.0f - tr.sawToothTable[i];
		if ( i < FUNCTABLE_SIZE / 2 ) {
			tr.triangleTable[i] = i < FUNCTABLE_SIZE / 4 ? (float)i / ( FUNCTABLE_SIZE / 4 ) : 1.0f - tr.triangleTable[i - FUNCTABLE_SIZE / 4];
		} else {
			tr.triangleTable[i] = -tr.triangleTable[i - FUNCTABLE_SIZE / 2];
		}
	}
	ref_R_NoiseInit();
	R_NoiseInit();	/* src/render/noise.zig's */
}

/* Draws the batch in tess with one side; s_log has what it did */
static void run( int ref, shader_t *shader, int fog, int iterator, int verts, int indexes, int dlights ) {
	side = ref;
	shader->optimalStageIteratorFunc = iterator == 0 ? ( ref ? ref_RB_StageIteratorGeneric : RB_StageIteratorGeneric )
		: iterator == 1 ? ( ref ? ref_RB_StageIteratorVertexLitTexture : RB_StageIteratorVertexLitTexture )
		: ( ref ? ref_RB_StageIteratorLightmappedMultitexture : RB_StageIteratorLightmappedMultitexture );
	( ref ? ref_RB_BeginSurface : RB_BeginSurface )( shader, fog );
	tess.numVertexes = verts;
	tess.numIndexes = indexes;
	tess.dlightBits = dlights;
	( ref ? ref_RB_EndSurface : RB_EndSurface )();
}

void s_run( int ref, shader_t *shader, int fog, int iterator, int verts, int indexes, int dlights ) {
	backEndCounters_t *pc = &backEnd.pc;
	log_len = 0;
	logf_( "" );
	if ( !setjmp( drop ) ) {
		run( ref, shader, fog, iterator, verts, indexes, dlights );
	}
	logf_( "counters %d %d %d %d %d %d\n", pc->c_shaders, pc->c_vertexes, pc->c_indexes, pc->c_totalIndexes, pc->c_dlightVertexes, pc->c_dlightIndexes );
	logf_( "tess %d %d fog %d dlight %d passes %d shader %d time %08llx\n", tess.numVertexes, tess.numIndexes, tess.fogNum, tess.dlightBits,
		tess.numPasses, tess.shader == shader, HASHF( &tess.shaderTime, 4, 1, 1 ) );
	logf_( "xyz %016llx\n", HASHF( tess.xyz, 16, 4, SHADER_MAX_VERTEXES ) );
	logf_( "normal %016llx\n", HASHF( tess.normal, 16, 4, SHADER_MAX_VERTEXES ) );
	logf_( "indexes %016llx\n", HASH( tess.indexes, sizeof( tess.indexes ) ) );
	logf_( "texcoords %016llx\n", HASHF( tess.texCoords, 16, 4, SHADER_MAX_VERTEXES ) );
	logf_( "vertex colors %016llx\n", HASH( tess.vertexColors, sizeof( tess.vertexColors ) ) );
	logf_( "colors %016llx\n", HASH( tess.svars.colors, sizeof( tess.svars.colors ) ) );
	/* (svars.texcoords may differ: the port only writes there what isn't in tess.texCoords) */
	logf_( "constant %016llx\n", HASH( tess.constantColor255, sizeof( tess.constantColor255 ) ) );
}
/* a flare's colour in the fog, as tr_flares.c asks for it */
unsigned s_flare( int ref, int fog, unsigned color ) {
	byte rgba[4];
	memcpy( rgba, &color, 4 );
	tess.numVertexes = 1;
	tess.fogNum = fog;
	( ref ? ref_RB_CalcModulateColorsByFog : RB_CalcModulateColorsByFog )( rgba );
	memcpy( &color, rgba, 4 );
	return color;
}

const char *s_log( size_t *len ) { *len = log_len; return log_buf; }

/* the same batch many times, for its time */
void s_bench( int ref, shader_t *shader, int fog, int iterator, int verts, int indexes, int dlights, int times ) {
	quiet = 1;
	while ( times-- ) {
		run( ref, shader, fog, iterator, verts, indexes, dlights );
	}
	quiet = 0;
}

void s_sizes( size_t out[6] ) {
	out[0] = sizeof( shaderCommands_t ); out[1] = sizeof( backEndState_t ); out[2] = sizeof( shader_t );
	out[3] = sizeof( rhiDraw_t ); out[4] = offsetof( shaderCommands_t, xstages ); out[5] = sizeof( trGlobals_t );
}
