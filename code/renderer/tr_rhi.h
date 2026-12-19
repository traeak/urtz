/*
===========================================================================
tr_rhi.h -- render hardware interface

The seam between the Quake 3 renderer front/back end and a graphics API.
Everything above this line computes geometry, colours, texture coordinates
and texels on the CPU exactly as before; everything below it only moves
that data to the GPU.  Two implementations:

  tr_rhi_gl.c     the original OpenGL 1.x path (reference)
  (src/render)    SDL3 GPU (Vulkan / Metal / D3D12), selected by r_renderer

Rules for implementations
  * No retained pointers: every pointer passed in is only valid for the
    duration of the call (tess is overwritten after RB_EndSurface).
  * Matrices are column-major, OpenGL conventions (clip z in -w..w,
    y up).  Any depth-range or y-flip fix belongs in the implementation.
  * Enum values for blend/depth state are the GLS_* bits; texture filter,
    wrap and texenv values use the GL enum numbers as plain identifiers.

GL-only, not behind the seam: r_measureOverdraw, stereo, r_drawBuffer.
The stencil shadows, flares and debug views keep their original immediate
mode code under rhi.isGL, so the GL path stays a reference for the other;
the line primitive, the stencil modes and TestDepth are never used on GL.
===========================================================================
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

/* stencil shadows; 0 leaves the stencil buffer alone */
typedef enum {
	RHI_STENCIL_OFF,
	RHI_STENCIL_INCR,       /* count up where the depth test passes, no colour */
	RHI_STENCIL_DECR,       /* count down, no colour */
	RHI_STENCIL_NONZERO     /* draw only where the count isn't 0 */
} rhiStencil_t;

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

	const float		*xyz;			/* 3 floats per vertex */
	int				xyzStride;		/* bytes */

	const byte		*colors;		/* 4 bytes per vertex, or NULL for 'color' */
	float			color[4];

	/* unit 0 always textured; unit 1 when image[1] != NULL */
	struct image_s	*image[2];
	const float		*st[2];			/* 2 floats per vertex */
	int				stStride[2];	/* bytes */
	int				texEnv1;		/* GL_MODULATE / GL_ADD / GL_REPLACE / GL_DECAL */
} rhiDraw_t;

typedef struct {
	int		x, y;
	float	depth;		/* 0 near .. 1 far */
} rhiDepthTest_t;

typedef struct {
	const char *name;
	qboolean	isGL;		/* qgl* calls outside the seam are live */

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
	void	(*Finish)( void );
	/* components 3 = RGB, 4 = RGBA; bottom-up rows, GL default packing
	   (rows padded to 4 bytes) */
	void	(*ReadPixels)( int x, int y, int w, int h, int components, byte *out );

	/* ---- drawing ---- */
	void	(*Draw)( const rhiDraw_t *d );
	/* For each point (window x, y, as in ReadPixels, and window depth):
	   is what has been drawn there at that depth or further away?  Waits
	   for the GPU, so ask for all points of a view in one call. */
	void	(*TestDepth)( int count, const rhiDepthTest_t *points, qboolean *visible );

	/* ---- images ---- */
	void	(*ImageBegin)( struct image_s *image );
	void	(*ImageLevel)( struct image_s *image, int level, int internalFormat,
						   int w, int h, const byte *rgba );
	void	(*ImageSubLevel)( struct image_s *image, int w, int h, const byte *rgba );
	void	(*ImageFilter)( struct image_s *image, int minFilter, int magFilter, int anisotropy );
	void	(*ImageWrap)( struct image_s *image, int wrapClampMode );
	void	(*ImageBorderColor)( struct image_s *image, const float color[4] );
	void	(*ImageEnd)( struct image_s *image );
	/* change filtering of an existing image (r_textureMode) */
	void	(*ImageSetFilter)( struct image_s *image, int minFilter, int magFilter );
	void	(*DeleteAllImages)( void );
} rhiApi_t;

extern rhiApi_t	rhi;

void	RHI_InitGL( void );
void	RHI_InitGPU( void );	/* tr_rhi_gpu.c, needs UrtGpu_Active() */
void	RHI_PrintStats( void );

/* counters, bumped by implementations */
typedef enum {
	RHI_CALL_SETVIEWPORT, RHI_CALL_SETPROJECTION, RHI_CALL_SETMODELVIEW,
	RHI_CALL_SETDEPTHRANGE, RHI_CALL_SETCLIPPLANE, RHI_CALL_CLEAR,
	RHI_CALL_FINISH, RHI_CALL_READPIXELS, RHI_CALL_DRAW, RHI_CALL_TESTDEPTH,
	RHI_CALL_IMAGEBEGIN, RHI_CALL_IMAGELEVEL, RHI_CALL_IMAGESUBLEVEL,
	RHI_CALL_IMAGEFILTER, RHI_CALL_IMAGEWRAP, RHI_CALL_IMAGEBORDERCOLOR,
	RHI_CALL_IMAGEEND, RHI_CALL_IMAGESETFILTER, RHI_CALL_DELETEALLIMAGES,
	RHI_CALL_COUNT
} rhiCall_t;

extern unsigned long	rhiCallCount[RHI_CALL_COUNT];
extern unsigned long	rhiDrawCount[RHI_SRC_COUNT];

#endif
