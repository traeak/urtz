/*
===========================================================================
tr_rhi_gl.c -- OpenGL 1.x implementation of the render hardware interface

This is the reference path: it issues the same GL state as the renderer
did before the seam was introduced, so screenshots must match the
pre-seam binary.  It keeps using the glState cache helpers (GL_State,
GL_Bind, GL_Cull, GL_TexEnv, GL_SelectTexture) because code that is not
behind the seam yet still calls them directly.
===========================================================================
*/
#include "tr_local.h"

rhiApi_t		rhi;
unsigned long	rhiCallCount[RHI_CALL_COUNT];
unsigned long	rhiDrawCount[RHI_SRC_COUNT];

#define COUNT(c)	(rhiCallCount[RHI_CALL_##c]++)

// the portal clip plane is given in this space (Q3 view axis -> GL eye)
static const float s_flipMatrix[16] = {
	// convert from our coordinate system (looking down X)
	// to OpenGL's coordinate system (looking down -Z)
	0, 0, -1, 0,
	-1, 0, 0, 0,
	0, 1, 0, 0,
	0, 0, 0, 1
};

/*
==================
view state
==================
*/
static void GLR_SetViewport( int x, int y, int w, int h ) {
	COUNT(SETVIEWPORT);
	qglViewport( x, y, w, h );
	qglScissor( x, y, w, h );
}

static void GLR_SetProjection( const float m[16] ) {
	COUNT(SETPROJECTION);
	qglMatrixMode( GL_PROJECTION );
	qglLoadMatrixf( m );
	qglMatrixMode( GL_MODELVIEW );
}

static void GLR_SetModelView( const float m[16] ) {
	COUNT(SETMODELVIEW);
	qglLoadMatrixf( m );
}

static void GLR_SetDepthRange( float zNear, float zFar ) {
	COUNT(SETDEPTHRANGE);
	qglDepthRange( zNear, zFar );
}

static void GLR_SetClipPlane( const double plane[4] ) {
	COUNT(SETCLIPPLANE);
	if ( !plane ) {
		qglDisable( GL_CLIP_PLANE0 );
		return;
	}
	qglLoadMatrixf( s_flipMatrix );
	qglClipPlane( GL_CLIP_PLANE0, plane );
	qglEnable( GL_CLIP_PLANE0 );
}

static void GLR_Clear( int bits, const float color[4] ) {
	COUNT(CLEAR);
	if ( bits & GL_COLOR_BUFFER_BIT ) {
		qglClearColor( color[0], color[1], color[2], color[3] );
	}
	qglClear( bits );
}

static void GLR_Finish( void ) {
	COUNT(FINISH);
	qglFinish();
}

static void GLR_ReadPixels( int x, int y, int w, int h, int components, byte *out ) {
	COUNT(READPIXELS);
	qglReadPixels( x, y, w, h, components == 4 ? GL_RGBA : GL_RGB, GL_UNSIGNED_BYTE, out );
}

/*
==================
GLR_Draw
==================
*/
static void GLR_DrawElements( int numIndexes, const glIndex_t *indexes ) {
	qglDrawElements( GL_TRIANGLES, numIndexes, GL_INDEX_TYPE, indexes );
}

static void GLR_Draw( const rhiDraw_t *d ) {
	COUNT(DRAW);
	rhiDrawCount[d->source]++;

	GL_Cull( d->cullType );
	if ( d->polygonOffset ) {
		qglEnable( GL_POLYGON_OFFSET_FILL );
		qglPolygonOffset( r_offsetFactor->value, r_offsetUnits->value );
	}
	GL_State( d->stateBits );

	qglVertexPointer( 3, GL_FLOAT, d->xyzStride, d->xyz );

	if ( d->colors ) {
		qglEnableClientState( GL_COLOR_ARRAY );
		qglColorPointer( 4, GL_UNSIGNED_BYTE, 0, d->colors );
	} else {
		qglDisableClientState( GL_COLOR_ARRAY );
		qglColor4f( d->color[0], d->color[1], d->color[2], d->color[3] );
	}

	GL_SelectTexture( 0 );
	if ( d->st[0] ) {
		qglEnableClientState( GL_TEXTURE_COORD_ARRAY );
		qglTexCoordPointer( 2, GL_FLOAT, d->stStride[0], d->st[0] );
	} else {
		qglDisableClientState( GL_TEXTURE_COORD_ARRAY );
	}
	GL_Bind( d->image[0] );

	if ( d->image[1] ) {
		GL_SelectTexture( 1 );
		qglEnable( GL_TEXTURE_2D );
		GL_TexEnv( d->texEnv1 );
		qglEnableClientState( GL_TEXTURE_COORD_ARRAY );
		qglTexCoordPointer( 2, GL_FLOAT, d->stStride[1], d->st[1] );
		GL_Bind( d->image[1] );

		GLR_DrawElements( d->numIndexes, d->indexes );

		qglDisable( GL_TEXTURE_2D );
		qglDisableClientState( GL_TEXTURE_COORD_ARRAY );
		GL_SelectTexture( 0 );
	} else {
		GLR_DrawElements( d->numIndexes, d->indexes );
	}

	if ( d->polygonOffset ) {
		qglDisable( GL_POLYGON_OFFSET_FILL );
	}
}

/*
==================
images

The GL path edits the texture bound to the active unit, so ImageBegin
binds and ImageEnd unbinds, exactly as R_CreateImage used to.
==================
*/
static void GLR_ImageBegin( image_t *image ) {
	COUNT(IMAGEBEGIN);
	if ( qglActiveTextureARB ) {
		GL_SelectTexture( image->TMU );
	}
	GL_Bind( image );
}

static void GLR_ImageLevel( image_t *image, int level, int internalFormat, int w, int h, const byte *rgba ) {
	COUNT(IMAGELEVEL);
	qglTexImage2D( GL_TEXTURE_2D, level, internalFormat, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, rgba );
}

static void GLR_ImageSubLevel( image_t *image, int w, int h, const byte *rgba ) {
	COUNT(IMAGESUBLEVEL);
	qglTexSubImage2D( GL_TEXTURE_2D, 0, 0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, rgba );
}

static void GLR_ImageFilter( image_t *image, int minFilter, int magFilter, int anisotropy ) {
	COUNT(IMAGEFILTER);
	if ( anisotropy > 0 ) {
		qglTexParameteri( GL_TEXTURE_2D, GL_TEXTURE_MAX_ANISOTROPY_EXT, anisotropy );
	}
	qglTexParameterf( GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, minFilter );
	qglTexParameterf( GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, magFilter );
}

static void GLR_ImageWrap( image_t *image, int wrapClampMode ) {
	COUNT(IMAGEWRAP);
	qglTexParameterf( GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, wrapClampMode );
	qglTexParameterf( GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, wrapClampMode );
}

static void GLR_ImageBorderColor( image_t *image, const float color[4] ) {
	COUNT(IMAGEBORDERCOLOR);
	// Q3 quirk kept for pixel parity: this is called after ImageEnd has
	// bound texture 0, so the border colour never reached the fog image.
	qglTexParameterfv( GL_TEXTURE_2D, GL_TEXTURE_BORDER_COLOR, color );
}

static void GLR_ImageEnd( image_t *image ) {
	COUNT(IMAGEEND);
	qglBindTexture( GL_TEXTURE_2D, 0 );
	if ( image->TMU == 1 ) {
		GL_SelectTexture( 0 );
	}
}

static void GLR_ImageSetFilter( image_t *image, int minFilter, int magFilter ) {
	COUNT(IMAGESETFILTER);
	GL_Bind( image );
	qglTexParameterf( GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, minFilter );
	qglTexParameterf( GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, magFilter );
}

static void GLR_DeleteAllImages( void ) {
	int i;

	COUNT(DELETEALLIMAGES);
	for ( i = 0; i < tr.numImages; i++ ) {
		qglDeleteTextures( 1, &tr.images[i]->texnum );
	}
	Com_Memset( glState.currenttextures, 0, sizeof( glState.currenttextures ) );
	if ( qglBindTexture ) {
		if ( qglActiveTextureARB ) {
			GL_SelectTexture( 1 );
			qglBindTexture( GL_TEXTURE_2D, 0 );
			GL_SelectTexture( 0 );
			qglBindTexture( GL_TEXTURE_2D, 0 );
		} else {
			qglBindTexture( GL_TEXTURE_2D, 0 );
		}
	}
}

/*
==================
RHI_InitGL
==================
*/
void RHI_InitGL( void ) {
	rhi.name = "opengl";
	rhi.isGL = qtrue;
	rhi.SetViewport = GLR_SetViewport;
	rhi.SetProjection = GLR_SetProjection;
	rhi.SetModelView = GLR_SetModelView;
	rhi.SetDepthRange = GLR_SetDepthRange;
	rhi.SetClipPlane = GLR_SetClipPlane;
	rhi.Clear = GLR_Clear;
	rhi.Finish = GLR_Finish;
	rhi.ReadPixels = GLR_ReadPixels;
	rhi.Draw = GLR_Draw;
	rhi.ImageBegin = GLR_ImageBegin;
	rhi.ImageLevel = GLR_ImageLevel;
	rhi.ImageSubLevel = GLR_ImageSubLevel;
	rhi.ImageFilter = GLR_ImageFilter;
	rhi.ImageWrap = GLR_ImageWrap;
	rhi.ImageBorderColor = GLR_ImageBorderColor;
	rhi.ImageEnd = GLR_ImageEnd;
	rhi.ImageSetFilter = GLR_ImageSetFilter;
	rhi.DeleteAllImages = GLR_DeleteAllImages;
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
		"SetClipPlane", "Clear", "Finish", "ReadPixels", "Draw", "TestDepth",
		"ImageBegin", "ImageLevel", "ImageSubLevel", "ImageFilter",
		"ImageWrap", "ImageBorderColor", "ImageEnd", "ImageSetFilter",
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
