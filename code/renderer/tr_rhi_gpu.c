/*
===========================================================================
tr_rhi_gpu.c -- SDL3 GPU implementation of the render hardware interface

Translates rhiDraw_t / image_t into the plain structs of tr_gpu.h and
forwards to the Zig backend (src/render/gpu.zig).
===========================================================================
*/
#include "tr_local.h"
#include "tr_gpu.h"

rhiApi_t		rhi;
unsigned long	rhiCallCount[RHI_CALL_COUNT];
unsigned long	rhiDrawCount[RHI_SRC_COUNT];

#define COUNT(c)	(rhiCallCount[RHI_CALL_##c]++)

static int GPUR_BlendFactor( unsigned long bits ) {
	switch ( bits ) {
	case GLS_SRCBLEND_ZERO: case GLS_DSTBLEND_ZERO:					return GPU_BF_ZERO;
	case GLS_SRCBLEND_ONE: case GLS_DSTBLEND_ONE:					return GPU_BF_ONE;
	case GLS_DSTBLEND_SRC_COLOR:									return GPU_BF_SRC_COLOR;
	case GLS_DSTBLEND_ONE_MINUS_SRC_COLOR:							return GPU_BF_ONE_MINUS_SRC_COLOR;
	case GLS_SRCBLEND_SRC_ALPHA: case GLS_DSTBLEND_SRC_ALPHA:		return GPU_BF_SRC_ALPHA;
	case GLS_SRCBLEND_ONE_MINUS_SRC_ALPHA: case GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA:	return GPU_BF_ONE_MINUS_SRC_ALPHA;
	case GLS_SRCBLEND_DST_COLOR:									return GPU_BF_DST_COLOR;
	case GLS_SRCBLEND_ONE_MINUS_DST_COLOR:							return GPU_BF_ONE_MINUS_DST_COLOR;
	case GLS_SRCBLEND_DST_ALPHA: case GLS_DSTBLEND_DST_ALPHA:		return GPU_BF_DST_ALPHA;
	case GLS_SRCBLEND_ONE_MINUS_DST_ALPHA: case GLS_DSTBLEND_ONE_MINUS_DST_ALPHA:	return GPU_BF_ONE_MINUS_DST_ALPHA;
	case GLS_SRCBLEND_ALPHA_SATURATE:								return GPU_BF_SRC_ALPHA_SATURATE;
	default:
		ri.Error( ERR_DROP, "GPUR_BlendFactor: invalid blend bits 0x%lx\n", bits );
		return GPU_BF_ONE;
	}
}

static int GPUR_Cull( int cullType ) {
	// mirrors have the culling order reversed
	if ( cullType == CT_TWO_SIDED ) {
		return GPU_CULL_NONE;
	}
	if ( cullType == CT_BACK_SIDED ) {
		return backEnd.viewParms.isMirror ? GPU_CULL_FRONT : GPU_CULL_BACK;
	}
	return backEnd.viewParms.isMirror ? GPU_CULL_BACK : GPU_CULL_FRONT;
}

static int GPUR_TexEnv( int env ) {
	switch ( env ) {
	case GL_MODULATE:	return GPU_ENV_MODULATE;
	case GL_ADD:		return GPU_ENV_ADD;
	case GL_REPLACE:	return GPU_ENV_REPLACE;
	case GL_DECAL:		return GPU_ENV_DECAL;
	case RHI_ENV_LAYERS:	return GPU_ENV_LAYERS;
	default:
		ri.Error( ERR_DROP, "GPUR_TexEnv: invalid env '%d'\n", env );
		return GPU_ENV_MODULATE;
	}
}

static int GPUR_IsRGBFormat( int internalFormat ) {
	switch ( internalFormat ) {
	case 3: case GL_RGB: case GL_RGB4: case GL_RGB5: case GL_RGB8:
	case GL_RGB_S3TC: case GL_RGB4_S3TC:
		return 1;
	default:
		return 0;
	}
}

static int GPUR_Texnum( image_t *image ) {
	if ( !image ) {
		image = tr.defaultImage;
	}
	image->frameUsed = tr.frameCount;
	return image->texnum;
}

/*
==================
view state
==================
*/
static void GPUR_SetViewport( int x, int y, int w, int h ) {
	COUNT(SETVIEWPORT);
	UrtGpu_SetViewport( x, y, w, h );
}

static void GPUR_SetProjection( const float m[16] ) {
	COUNT(SETPROJECTION);
	UrtGpu_SetProjection( m );
}

static void GPUR_SetModelView( const float m[16] ) {
	COUNT(SETMODELVIEW);
	UrtGpu_SetModelView( m );
}

static void GPUR_SetDepthRange( float zNear, float zFar ) {
	COUNT(SETDEPTHRANGE);
	UrtGpu_SetDepthRange( zNear, zFar );
}

static void GPUR_SetClipPlane( const double plane[4] ) {
	COUNT(SETCLIPPLANE);
	UrtGpu_SetClipPlane( plane );
}

static void GPUR_Clear( int bits, const float color[4] ) {
	int gbits = 0;

	COUNT(CLEAR);
	if ( bits & GL_COLOR_BUFFER_BIT )	gbits |= GPU_CLEAR_COLOR;
	if ( bits & GL_DEPTH_BUFFER_BIT )	gbits |= GPU_CLEAR_DEPTH;
	if ( bits & GL_STENCIL_BUFFER_BIT )	gbits |= GPU_CLEAR_STENCIL;
	if ( gbits ) {
		UrtGpu_Clear( gbits, color );
	}
}

static void GPUR_ReadPixels( int x, int y, int w, int h, int components, byte *out ) {
	COUNT(READPIXELS);
	UrtGpu_ReadPixels( x, y, w, h, components, out );
}

/*
==================
GPUR_Draw
==================
*/
static void GPUR_Draw( const rhiDraw_t *d ) {
	gpuDraw_t	g;
	unsigned long bits = d->stateBits;

	COUNT(DRAW);
	rhiDrawCount[d->source]++;

	Com_Memset( &g, 0, sizeof( g ) );
	if ( bits & ( GLS_SRCBLEND_BITS | GLS_DSTBLEND_BITS ) ) {
		g.blend = 1;
		g.srcBlend = GPUR_BlendFactor( bits & GLS_SRCBLEND_BITS );
		g.dstBlend = GPUR_BlendFactor( bits & GLS_DSTBLEND_BITS );
	}
	g.depthTest = !( bits & GLS_DEPTHTEST_DISABLE );
	g.depthWrite = ( bits & GLS_DEPTHMASK_TRUE ) != 0;
	g.depthEqual = ( bits & GLS_DEPTHFUNC_EQUAL ) != 0;
	g.lineMode = ( bits & GLS_POLYMODE_LINE ) != 0;
	switch ( bits & GLS_ATEST_BITS ) {
	case GLS_ATEST_GT_0:	g.alphaTest = GPU_ATEST_GT_0; break;
	case GLS_ATEST_LT_80:	g.alphaTest = GPU_ATEST_LT_80; break;
	case GLS_ATEST_GE_80:	g.alphaTest = GPU_ATEST_GE_80; break;
	default:				g.alphaTest = GPU_ATEST_NONE; break;
	}
	g.lineList = d->primitive == RHI_PRIM_LINES;
	switch ( d->stencil ) {
	case RHI_STENCIL_INCR:		g.stencil = GPU_STENCIL_INCR; break;
	case RHI_STENCIL_DECR:		g.stencil = GPU_STENCIL_DECR; break;
	case RHI_STENCIL_NONZERO:	g.stencil = GPU_STENCIL_NONZERO; break;
	default:					g.stencil = GPU_STENCIL_OFF; break;
	}
	g.cull = GPUR_Cull( d->cullType );
	g.polygonOffset = d->polygonOffset ? 1 : 0;

	g.numVertexes = d->numVertexes;
	g.numIndexes = d->numIndexes;
	g.indexes = d->indexes;
	g.sameIndexes = d->sameIndexes;
	g.xyz = d->xyz;
	g.xyzStride = d->xyzStride;
	g.colors = d->colors;
	g.color[0] = d->color[0];
	g.color[1] = d->color[1];
	g.color[2] = d->color[2];
	g.color[3] = d->color[3];
	Com_Memcpy( g.light, d->light, sizeof( g.light ) );
	g.soft = d->soft;
	g.shine[0] = d->shine[0];
	g.shine[1] = d->shine[1];
	g.map = d->map != 0;
	g.shadow = d->shadow;
	g.entity = d->entity;
	g.entityIndexes = d->entityIndexes;

	g.tex[0] = GPUR_Texnum( d->image[0] );
	g.st[0] = d->st[0];
	g.stStride[0] = d->stStride[0];
	if ( d->image[1] ) {
		g.tex[1] = GPUR_Texnum( d->image[1] );
		g.st[1] = d->st[1];
		g.stStride[1] = d->stStride[1];
		g.texEnv = GPUR_TexEnv( d->texEnv1 );
	}

	UrtGpu_Draw( &g );
}

static void GPUR_Smooth( int mode, int x, int y, int w, int h ) {
	COUNT(SMOOTH);
	UrtGpu_Smooth( mode, x, y, w, h );
}

static void GPUR_Sharpen( int x, int y, int w, int h, float amount ) {
	COUNT(SHARPEN);
	UrtGpu_Sharpen( x, y, w, h, amount );
}

static void GPUR_Bloom( int x, int y, int w, int h, float strength, float threshold ) {
	COUNT(BLOOM);
	UrtGpu_Bloom( x, y, w, h, strength, threshold );
}

static void GPUR_Shafts( int x, int y, int w, int h, const float sun[3], const float slope[2], const gpuCamera_t *camera, float strength ) {
	COUNT(SHAFTS);
	UrtGpu_Shafts( x, y, w, h, sun, slope, camera, strength );
}

static qboolean GPUR_ShadowOf( int entity, int shadow, const int *sizes, int count ) {
	return UrtGpu_ShadowOf( entity, shadow, sizes, count ) != 0;
}

static void GPUR_Shadows( int count, const gpuShadow_t *shadows ) {
	COUNT(SHADOWS);
	UrtGpu_Shadows( count, shadows );
}

static void GPUR_Occlude( int x, int y, int w, int h, float strength, float radius, qboolean soft, float shine ) {
	COUNT(OCCLUDE);
	UrtGpu_Occlude( x, y, w, h, strength, radius, soft, shine );
}

static void GPUR_TestDepth( int count, const rhiDepthTest_t *points, qboolean *visible ) {
	gpuDepthTest_t	p[64];
	int				v[64];
	int				i, n;

	COUNT(TESTDEPTH);
	for ( ; count > 0 ; count -= n, points += n, visible += n ) {
		n = count < 64 ? count : 64;
		for ( i = 0 ; i < n ; i++ ) {
			p[i].x = points[i].x;
			p[i].y = points[i].y;
			p[i].depth = points[i].depth;
			p[i].id = points[i].id;
		}
		UrtGpu_TestDepth( n, p, v );
		for ( i = 0 ; i < n ; i++ ) {
			visible[i] = v[i] ? qtrue : qfalse;
		}
	}
}

/*
==================
images
==================
*/
static void GPUR_ImageLevel( image_t *image, int level, int internalFormat, int w, int h, const byte *rgba ) {
	COUNT(IMAGELEVEL);
	UrtGpu_ImageLevel( image->texnum, image->mipmap, level, GPUR_IsRGBFormat( internalFormat ), w, h, rgba );
}

static void GPUR_ImageSubLevel( image_t *image, int w, int h, const byte *rgba ) {
	COUNT(IMAGESUBLEVEL);
	// only cinematics update images in place, and they are GL_RGB8
	UrtGpu_ImageSubLevel( image->texnum, 1, w, h, rgba );
}

static void GPUR_ImageFilter( image_t *image, int minFilter, int magFilter, int anisotropy ) {
	COUNT(IMAGEFILTER);
	UrtGpu_ImageFilter( image->texnum, minFilter, magFilter, anisotropy );
}

static void GPUR_ImageWrap( image_t *image, int wrapClampMode ) {
	COUNT(IMAGEWRAP);
	UrtGpu_ImageWrap( image->texnum, wrapClampMode != GL_REPEAT );
}

static void GPUR_ImageSetFilter( image_t *image, int minFilter, int magFilter ) {
	COUNT(IMAGESETFILTER);
	UrtGpu_ImageFilter( image->texnum, minFilter, magFilter, 0 );
}

static void GPUR_DeleteAllImages( void ) {
	COUNT(DELETEALLIMAGES);
	UrtGpu_DeleteAllImages();
}

/*
==================
RHI_InitGPU
==================
*/
void RHI_InitGPU( void ) {
	gpuConfig_t cfg;

	rhi.name = "sdl_gpu";
	rhi.SetViewport = GPUR_SetViewport;
	rhi.SetProjection = GPUR_SetProjection;
	rhi.SetModelView = GPUR_SetModelView;
	rhi.SetDepthRange = GPUR_SetDepthRange;
	rhi.SetClipPlane = GPUR_SetClipPlane;
	rhi.Clear = GPUR_Clear;
	rhi.ReadPixels = GPUR_ReadPixels;
	rhi.Draw = GPUR_Draw;
	rhi.TestDepth = GPUR_TestDepth;
	rhi.Smooth = GPUR_Smooth;
	rhi.Sharpen = GPUR_Sharpen;
	rhi.Bloom = GPUR_Bloom;
	rhi.Shafts = GPUR_Shafts;
	rhi.ShadowOf = GPUR_ShadowOf;
	rhi.Shadows = GPUR_Shadows;
	rhi.Occlude = GPUR_Occlude;
	rhi.ImageLevel = GPUR_ImageLevel;
	rhi.ImageSubLevel = GPUR_ImageSubLevel;
	rhi.ImageFilter = GPUR_ImageFilter;
	rhi.ImageWrap = GPUR_ImageWrap;
	rhi.ImageSetFilter = GPUR_ImageSetFilter;
	rhi.DeleteAllImages = GPUR_DeleteAllImages;

	cfg.offsetFactor = r_offsetFactor->value;
	cfg.offsetUnits = r_offsetUnits->value;
	UrtGpu_Configure( &cfg );
}

/*
==================
RHI_PrintStats

r_rhiStats 1: per-entry-point and per-source call counts, printed at
renderer shutdown, to prove which paths a test actually exercised.
==================
*/
void RHI_PrintStats( void ) {
	static const char *calls[RHI_CALL_COUNT] = {
		"SetViewport", "SetProjection", "SetModelView", "SetDepthRange",
		"SetClipPlane", "Clear", "ReadPixels", "Draw", "TestDepth", "Smooth", "Sharpen", "Bloom", "Shafts", "Shadows", "Occlude",
		"ImageLevel", "ImageSubLevel", "ImageFilter", "ImageWrap", "ImageSetFilter",
		"DeleteAllImages"
	};
	static const char *sources[RHI_SRC_COUNT] = {
		"stage", "multitex", "vertexlit", "lightmapped", "fog", "dlight", "tris", "sky", "misc",
		"shadow", "debug"
	};
	int i;

	ri.Printf( PRINT_ALL, "rhi %s calls:", rhi.name );
	for ( i = 0; i < RHI_CALL_COUNT; i++ ) {
		ri.Printf( PRINT_ALL, " %s=%lu", calls[i], rhiCallCount[i] );
	}
	ri.Printf( PRINT_ALL, "\nrhi %s draws:", rhi.name );
	for ( i = 0; i < RHI_SRC_COUNT; i++ ) {
		ri.Printf( PRINT_ALL, " %s=%lu", sources[i], rhiDrawCount[i] );
	}
	ri.Printf( PRINT_ALL, "\n" );
}
