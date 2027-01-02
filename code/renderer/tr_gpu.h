/*
===========================================================================
tr_gpu.h -- C side of the SDL3 GPU backend (src/render/gpu.zig)

Plain C types only: this header is also translated for Zig (via
src/c/platform.h), so it must not include any renderer headers.
src/render/rhi.zig converts the renderer's rhiDraw_t / image_t into these.
===========================================================================
*/
#ifndef TR_GPU_H
#define TR_GPU_H

/* blend factors (GL names) */
enum {
	GPU_BF_ZERO, GPU_BF_ONE, GPU_BF_SRC_COLOR, GPU_BF_ONE_MINUS_SRC_COLOR,
	GPU_BF_SRC_ALPHA, GPU_BF_ONE_MINUS_SRC_ALPHA, GPU_BF_DST_COLOR,
	GPU_BF_ONE_MINUS_DST_COLOR, GPU_BF_DST_ALPHA, GPU_BF_ONE_MINUS_DST_ALPHA,
	GPU_BF_SRC_ALPHA_SATURATE
};

/* texture combine for the second texture (first is always modulated by the
   vertex colour, as GL_MODULATE on unit 0) */
enum { GPU_ENV_NONE, GPU_ENV_MODULATE, GPU_ENV_ADD, GPU_ENV_REPLACE, GPU_ENV_DECAL,
	GPU_ENV_LAYERS	/* RHI_ENV_LAYERS */ };

/* rhiDraw_t's stored */
#define RHI_STORED_MAP		1
#define RHI_STORED_MODELS	2

/* alpha test */
enum { GPU_ATEST_NONE, GPU_ATEST_GT_0, GPU_ATEST_LT_80, GPU_ATEST_GE_80 };

/* face culling, already resolved for mirror views (GL glCullFace names) */
enum { GPU_CULL_NONE, GPU_CULL_FRONT, GPU_CULL_BACK };

/* stencil shadows: count volume faces (no colour), then draw where != 0 */
enum { GPU_STENCIL_OFF, GPU_STENCIL_INCR, GPU_STENCIL_DECR, GPU_STENCIL_NONZERO };

/* clear bits */
enum { GPU_CLEAR_COLOR = 1, GPU_CLEAR_DEPTH = 2, GPU_CLEAR_STENCIL = 4 };

/* the light on a model, 0 to 255 */
typedef struct {
	float	ambient[4];		/* from everywhere */
	float	directed[4];	/* from where it is strongest */
	float	dir[4];			/* where that is, in the model's space */
	float	dark[4];		/* the colour of what faces away from it */
	/* eye[3] != 0: the second texture is a reflection (TCGEN_ENVIRONMENT_MAPPED) */
	float	eye[4];			/* where that is seen from, in the model's space */
	float	moved[4];		/* and how far its coordinates are moved */
} gpuModelLight_t;

typedef struct {
	/* pipeline state */
	unsigned char	blend;			/* 0 = off */
	unsigned char	srcBlend, dstBlend;
	unsigned char	depthTest, depthWrite, depthEqual;
	unsigned char	lineMode;		/* triangles as outlines */
	unsigned char	lineList;		/* two indexes per line */
	unsigned char	stencil;		/* GPU_STENCIL_* */
	unsigned char	cull;
	unsigned char	polygonOffset;
	/* shader state */
	unsigned char	texEnv;
	unsigned char	alphaTest;

	int				numVertexes;
	int				numIndexes;
	const unsigned int	*indexes;
	unsigned int	sameIndexes;	/* as rhiDraw_t's */

	const float		*xyz;
	int				xyzStride;
	const unsigned char	*colors;	/* NULL: use color */
	float			color[4];
	const float		*normals;		/* as rhiDraw_t's */
	const gpuModelLight_t	*modelLight;

	int				tex[2];			/* texnum; tex[1] == 0 when single textured */
	const float		*st[2];
	int				stStride[2];

	float			light[4];		/* light[3] != 0: as rhiDraw_t's */
	float			soft;			/* as rhiDraw_t's */
	unsigned char	map;
	float			shine[2];		/* as rhiDraw_t's */
	float			detail;			/* as rhiDraw_t's */
	int				detailSize[2];	/* that image's width and height */
	float			relief[4];		/* as rhiDraw_t's */
	int				reliefTex[2];
	int				shadow;			/* as rhiDraw_t's */
	int				entity;			/* as rhiDraw_t's */
	int				entityIndexes;
	unsigned char	stored;			/* as rhiDraw_t's */
	int				storedFirst;
} gpuDraw_t;

/* r_playerShadows: one player's, for UrtGpu_Shadows */
#define GPU_SHADOWS_MAX	16
#define GPU_SHADOW_PIXELS	512
typedef struct gpuShadow_s {
	/* from the eye's space to the light's, in the game's units: across the light,
	   0 in the middle, and away from it, 0 where the shadow's reach begins */
	float	across[4], down[4], away[4];
	float	extent;			/* half of how much is looked at across */
	int		pixels;			/* the size of the light's picture of them, GPU_SHADOW_PIXELS or less */
	float	depth;			/* how far it reaches */
	float	fade;			/* from how far on it gets weaker */
	float	strength;		/* 0 to 1 */
	int		x, y, w, h;		/* where it can be seen, in GL window coordinates */
} gpuShadow_t;

/* r_sunShafts: where the view is from */
typedef struct gpuCamera_s {
	float	axis[3][3];		/* ahead, left, up */
	float	origin[3];
	int		time;			/* milliseconds, the game's */
} gpuCamera_t;

/* filled by src/render/rhi.zig from r_offsetFactor / r_offsetUnits */
typedef struct {
	float	offsetFactor;
	float	offsetUnits;
} gpuConfig_t;

/* one point of UrtGpu_TestDepth: GL window coordinates and depth */
typedef struct {
	int		x, y;
	float	depth;
	unsigned	id;		/* rhiDepthTest_t's */
} gpuDepthTest_t;

/* implemented in Zig (src/render/gpu.zig) */
int		UrtGpu_Active( void );
void	UrtGpu_Configure( const gpuConfig_t *cfg );
void	UrtGpu_SetViewport( int x, int y, int w, int h );
void	UrtGpu_SetProjection( const float *m );
void	UrtGpu_SetModelView( const float *m );
void	UrtGpu_SetDepthRange( float zNear, float zFar );
void	UrtGpu_SetClipPlane( const double *plane );	/* NULL disables */
void	UrtGpu_Clear( int bits, const float *color );
void	UrtGpu_ReadPixels( int x, int y, int w, int h, int components, unsigned char *out );
void	UrtGpu_Draw( const gpuDraw_t *d );
int		UrtGpu_StoreMap( int count, const void *vertexes );
int		UrtGpu_StoreModels( int count, const void *vertexes );
/* what these and the effects need, made before it is used */
enum {
	GPU_EFFECT_FXAA = 1, GPU_EFFECT_SMAA = 2, GPU_EFFECT_SHARPEN = 4, GPU_EFFECT_BLOOM = 8, GPU_EFFECT_SHAFTS = 16,
	GPU_EFFECT_OCCLUSION = 32, GPU_EFFECT_SHINE = 64, GPU_EFFECT_SHADOWS = 128, GPU_EFFECT_SOFT = 256
};
void	UrtGpu_Prepare( const gpuDraw_t *d );
void	UrtGpu_PrepareClear( int bits );
void	UrtGpu_PrepareEffects( int effects );
int		UrtGpu_EnterSmall( void );
void	UrtGpu_Enlarge( int x, int y, int w, int h );
void	UrtGpu_Smooth( int mode, int x, int y, int w, int h );
void	UrtGpu_Sharpen( int x, int y, int w, int h, float amount );
void	UrtGpu_Bloom( int x, int y, int w, int h, float strength, float threshold );
void	UrtGpu_Shafts( int x, int y, int w, int h, const float sun[3], const float slope[2], const gpuCamera_t *camera, float strength );	/* sun can be NULL */
int		UrtGpu_ShadowOf( int entity, int shadow, const int *sizes, int count );
void	UrtGpu_Shadows( int count, const gpuShadow_t *shadows );
void	UrtGpu_Occlude( int x, int y, int w, int h, float strength, float radius, int soft, float shine );
void	UrtGpu_TestDepth( int count, const gpuDepthTest_t *points, int *visible );
/* whether the images made from here on may be kept compressed (r_compressTextures) */
void	UrtGpu_ImageBlocks( int on );
void	UrtGpu_ImageLevel( int texnum, int mipmapped, int level, int rgbOnly, int w, int h, const unsigned char *rgba );
void	UrtGpu_ImageSubLevel( int texnum, int rgbOnly, int w, int h, const unsigned char *rgba );
void	UrtGpu_ImageFilter( int texnum, int minFilter, int magFilter, int anisotropy );
void	UrtGpu_ImageWrap( int texnum, int clamp );
void	UrtGpu_DeleteAllImages( void );
/* whether a shader blends with the alpha of what was drawn before it; clears the scene if that
   changes */
void	UrtGpu_KeepAlpha( int keep );
const char *UrtGpu_DriverName( void );
int		UrtGpu_MaxTextureSize( void );

#endif
