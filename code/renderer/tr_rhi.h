/*
===========================================================================
tr_rhi.h -- render hardware interface

The seam between the Quake 3 renderer front/back end and a graphics API.
Everything above this line computes geometry, colours, texture coordinates
and texels on the CPU exactly as before; everything below it only moves
that data to the GPU.  The implementation is src/render/rhi.zig over
src/render/gpu.zig: SDL3 GPU (Vulkan / Metal / D3D12).  The original OpenGL
one, which it was checked against, is in git history.

Rules for implementations
  * No retained pointers: every pointer passed in is only valid for the
    duration of the call (tess is overwritten after RB_EndSurface).
  * Matrices are column-major, OpenGL conventions (clip z in -w..w,
    y up).  Any depth-range or y-flip fix belongs in the implementation.
  * Enum values for blend/depth state are the GLS_* bits; texture filter,
    wrap and texenv values use the GL enum numbers as plain identifiers
    (tr_glconst.h).
=====================================================================
*/
#ifndef TR_RHI_H
#define TR_RHI_H

/* included from tr_local.h */

struct image_s;

/* who issued a draw -- only used for the r_rhiStats counters */
typedef enum {
	RHI_SRC_STAGE,          /* generic shader stage */
	RHI_SRC_MULTITEX,       /* collapsed two-texture stage */
	RHI_SRC_VERTEXLIT,      /* RB_StageIteratorVertexLitTexture */
	RHI_SRC_LIGHTMAPPED,    /* RB_StageIteratorLightmappedMultitexture */
	RHI_SRC_FOG,
	RHI_SRC_DLIGHT,
	RHI_SRC_TRIS,           /* r_showtris */
	RHI_SRC_SKY,            /* sky box sides */
	RHI_SRC_MISC,           /* beams, cinematic quad */
	RHI_SRC_SHADOW,         /* stencil shadow volumes and the darkening quad */
	RHI_SRC_DEBUG,          /* r_shownormals, r_debugSurface, r_showImages, axes */
	RHI_SRC_COUNT
} rhiSource_t;

typedef enum {
	RHI_PRIM_TRIANGLES,
	RHI_PRIM_LINES          /* two indexes per line, one pixel wide */
} rhiPrimitive_t;

#include "tr_gpu.h"		/* gpuShadow_t */

/* stencil shadows; 0 leaves the stencil buffer alone */
typedef enum {
	RHI_STENCIL_OFF,
	RHI_STENCIL_INCR,       /* count up where the depth test passes, no colour */
	RHI_STENCIL_DECR,       /* count down, no colour */
	RHI_STENCIL_NONZERO     /* draw only where the count isn't 0 */
} rhiStencil_t;

/* texEnv1: the lit first image, the second lit the same way added to it, and the first again over
   both by its alpha (src/render/layers.zig) */
#define RHI_ENV_LAYERS	0x10000

typedef struct {
	rhiSource_t		source;
	rhiPrimitive_t	primitive;
	rhiStencil_t	stencil;

	unsigned long	stateBits;		/* GLS_* blend / depth / alpha test / polymode */
	int				cullType;		/* CT_*; mirror views are handled below the seam */
	qboolean		polygonOffset;	/* r_offsetFactor / r_offsetUnits */

	int				numVertexes;
	int				numIndexes;
	const glIndex_t	*indexes;
	unsigned int	sameIndexes;	/* != 0: draws with this number, one after the other, have the same indexes */

	const float		*xyz;			/* 3 floats per vertex */
	int				xyzStride;		/* bytes */

	const byte		*colors;		/* 4 bytes per vertex, or NULL for 'color' */
	float			color[4];


	/* != NULL: 4 floats per vertex, and instead of 'colors' the light on a model, worked out from
	   them on the GPU (r_modelLight).  Not with 'light', and with a second image
	   only as RHI_ENV_LAYERS, whose coordinates the GPU works out too, by 'eye' and 'moved' */
	const float		*normals;
	const gpuModelLight_t	*modelLight;

	/* unit 0 always textured; unit 1 when image[1] != NULL */
	struct image_s	*image[2];
	const float		*st[2];			/* 2 floats per vertex */
	int				stStride[2];	/* bytes */
	int				texEnv1;		/* GL_MODULATE / GL_ADD / GL_REPLACE / GL_DECAL / RHI_ENV_LAYERS */

	/* light[3] != 0: the light of a dynamic light, for each pixel
	   (r_dlightMode).  Its place in the space of xyz, and 1 / how far it
	   reaches; 'color' is its colour, with 1 / how many times this is drawn,
	   and 'colors' the normals (x * 127.5 + 127.5) */
	float			light[4];

	/* != 0: smoke and the like, which fades where it is less than this far, in
	   the game's units, from the map behind it (after Occlude with 'soft') */
	float			soft;
	qboolean		map;			/* the map and its doors: what that is measured to */
	float			shine[2];		/* r_shine: how strongly it reflects, 0 to 1, and how blurred */
	float			detail;			/* r_textureDetail: how much grain image[0] gets up close; below 0: image[1] */
	int				detailSize[2];	/* that image's width and height */
	/* relief[3] != 0: r_relief, how much of its relief image[0] gets (or, with 'light', what has its
	   coordinates); below 0: image[1].  Before it where the eye is, in the space of xyz */
	float			relief[4];
	struct image_s	*reliefImage[2];	/* how it rises, and with the lightmap's coordinates where the light comes from */

	/* != 0: not to be seen, but in the light's picture of a player's shadow (Shadows): 1 + 2 * its
	   number for the player, 2 + 2 * its number for the map near them */
	int				shadow;

	/* != 0: only this entity of the refdef's is drawn, 1 + its number: ShadowOf can have it again */
	int				entity;
	int				entityIndexes;	/* how many indexes that is of its model (r_smoothModels draws more) */

	/* the vertexes are StoreMap's or StoreModels' (RHI_STORED_*), from storedFirst on, and not the
	   arrays above; those of StoreModels have normals, so `normals` must not be NULL then */
	int				stored;
	int				storedFirst;
} rhiDraw_t;

typedef struct {
	int		x, y;
	float	depth;		/* 0 near .. 1 far */
	unsigned	id;		/* the same for the same thing in each frame, and for nothing else */
} rhiDepthTest_t;

typedef struct {
	const char *name;

	/* ---- frame / view state (persists until changed) ---- */
	void	(*SetViewport)( int x, int y, int w, int h );	/* also the scissor */
	void	(*SetProjection)( const float m[16] );
	void	(*SetModelView)( const float m[16] );
	void	(*SetDepthRange)( float zNear, float zFar );
	/* portal clip plane in world space, transformed by the current view;
	   NULL disables */
	void	(*SetClipPlane)( const double plane[4] );
	/* GL_COLOR_BUFFER_BIT / GL_DEPTH_BUFFER_BIT / GL_STENCIL_BUFFER_BIT,
	   limited to the current viewport */
	void	(*Clear)( int bits, const float color[4] );
	/* components 3 = RGB, 4 = RGBA; bottom-up rows, GL default packing
	   (rows padded to 4 bytes) */
	void	(*ReadPixels)( int x, int y, int w, int h, int components, byte *out );

	/* ---- drawing ---- */
	void	(*Draw)( const rhiDraw_t *d );
	/* the vertexes of the map that never change (r_mapOnCard): kept until the next, or until
	   DeleteAllImages; count 0: only drops what there is.  qfalse without memory */
	qboolean	(*StoreMap)( int count, const void *vertexes );	/* vertex.zig's Vertex */
	/* the same for the models of one pose (r_modelsOnCard) */
	qboolean	(*StoreModels)( int count, const void *vertexes );
	/* while a map loads: makes what will be needed to draw like this, of which only the state
	   counts (stateBits, cullType, polygonOffset, primitive, stencil, and soft: whether it
	   fades), to Clear, and for the effects that are on (GPU_EFFECT_*).  What wasn't prepared is
	   made when it is first used, which takes a moment then */
	void	(*Prepare)( const rhiDraw_t *d );
	void	(*PrepareClear)( int bits );
	void	(*PrepareEffects)( int effects );
	/* For each point (window x, y, as in ReadPixels, and window depth):
	   is what has been drawn there at that depth or further away?  Doesn't
	   wait for the GPU: it says what was so a frame or two ago for the same
	   id, and no if that isn't known.  Ask for all points of a view in one call. */
	void	(*TestDepth)( int count, const rhiDepthTest_t *points, qboolean *visible );

	/* r_supersample below 1: a view of the world is drawn with fewer pixels from here on, if
	   that returns qtrue, until Enlarge puts this part of the window there at its full size */
	qboolean	(*EnterSmall)( void );
	void	(*Enlarge)( int x, int y, int w, int h );
	/* smooths the edges in this part of what has been drawn (r_edgeAA, its mode); what is
	   drawn later isn't changed */
	void	(*Smooth)( int mode, int x, int y, int w, int h );
	/* the same, sharper: by amount, 0 to 1 (r_sharpen) */
	void	(*Sharpen)( int x, int y, int w, int h, float amount );
	/* the same for a glow around what is brighter than threshold (r_bloom) */
	void	(*Bloom)( int x, int y, int w, int h, float strength, float threshold );
	/* the same for light past what hides the sun (r_sunShafts).  sun: where it is, right, up and
	   ahead, or NULL if none is seen: the light that was there goes over some frames, so call it for
	   each view of the world; slope: how far right and up the view goes, one ahead */
	void	(*Shafts)( int x, int y, int w, int h, const float sun[3], const float slope[2], const gpuCamera_t *camera, float strength );

	/* r_playerShadows: draws what has been drawn of this entity in this view, as with 'shadow' (see
	   rhiDraw_t).  Only if that is all of a model, by 'entityIndexes': one of the numbers in 'sizes'.
	   False if not */
	qboolean	(*ShadowOf)( int entity, int shadow, const int *sizes, int count );
	/* r_playerShadows: the shadows that the next Occlude puts on the map; after what is drawn for
	   them */
	void	(*Shadows)( int count, const gpuShadow_t *shadows );
	/* less light where the opaque surfaces of this view meet (r_ssao), once they and nothing
	   else are drawn; radius: how far apart they can be.  soft: what is drawn later in this
	   view can fade towards the map (r_softSmoke); with strength 0, only that.  shine: how
	   strongly what is drawn with 'shine' reflects what is on the screen (r_shine) */
	void	(*Occlude)( int x, int y, int w, int h, float strength, float radius, qboolean soft, float shine );

	/* ---- images ---- */
	void	(*ImageLevel)( struct image_s *image, int level, int internalFormat,
						   int w, int h, const byte *rgba );
	void	(*ImageSubLevel)( struct image_s *image, int w, int h, const byte *rgba );
	void	(*ImageFilter)( struct image_s *image, int minFilter, int magFilter, int anisotropy );
	void	(*ImageWrap)( struct image_s *image, int wrapClampMode );
	/* change filtering of an existing image (r_textureMode) */
	void	(*ImageSetFilter)( struct image_s *image, int minFilter, int magFilter );
	void	(*DeleteAllImages)( void );
} rhiApi_t;

extern rhiApi_t	rhi;

void	RHI_InitGPU( void );	/* src/render/rhi.zig, needs UrtGpu_Active() */
void	RHI_PrintStats( void );

/* counters, bumped by implementations */
typedef enum {
	RHI_CALL_SETVIEWPORT, RHI_CALL_SETPROJECTION, RHI_CALL_SETMODELVIEW,
	RHI_CALL_SETDEPTHRANGE, RHI_CALL_SETCLIPPLANE, RHI_CALL_CLEAR,
	RHI_CALL_READPIXELS, RHI_CALL_DRAW, RHI_CALL_TESTDEPTH, RHI_CALL_SMOOTH, RHI_CALL_SHARPEN, RHI_CALL_BLOOM, RHI_CALL_SHAFTS, RHI_CALL_SHADOWS, RHI_CALL_OCCLUDE,
	RHI_CALL_IMAGELEVEL, RHI_CALL_IMAGESUBLEVEL,
	RHI_CALL_IMAGEFILTER, RHI_CALL_IMAGEWRAP,
	RHI_CALL_IMAGESETFILTER, RHI_CALL_DELETEALLIMAGES,
	RHI_CALL_COUNT
} rhiCall_t;

extern unsigned long	rhiCallCount[RHI_CALL_COUNT];
extern unsigned long	rhiDrawCount[RHI_SRC_COUNT];

#endif
