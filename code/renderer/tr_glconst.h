/*
===========================================================================
tr_glconst.h -- the OpenGL numbers the renderer still uses as names

The renderer grew up on OpenGL and names its clear bits, texture formats,
filters, wrap modes and texture environments by the GL_* numbers.  There is
no OpenGL behind them any more: the seam (tr_rhi.h) takes them as plain
identifiers and src/render/rhi.zig translates them.  The values are GL's, because
shader scripts' results (shader_t) and the Zig code that mirrors them hold
the numbers.
===========================================================================
*/
#ifndef TR_GLCONST_H
#define TR_GLCONST_H

/* rhi.Clear */
#define GL_DEPTH_BUFFER_BIT				0x00000100
#define GL_STENCIL_BUFFER_BIT			0x00000400
#define GL_COLOR_BUFFER_BIT				0x00004000

/* rhiDraw_t.texEnv1, shader_t.multitextureEnv */
#define GL_ADD							0x0104
#define GL_REPLACE						0x1E01
#define GL_MODULATE						0x2100
#define GL_DECAL						0x2101

/* rhi.ImageWrap */
#define GL_CLAMP						0x2900
#define GL_REPEAT						0x2901

/* rhi.ImageFilter */
#define GL_NEAREST						0x2600
#define GL_LINEAR						0x2601
#define GL_NEAREST_MIPMAP_NEAREST		0x2700
#define GL_LINEAR_MIPMAP_NEAREST		0x2701
#define GL_NEAREST_MIPMAP_LINEAR		0x2702
#define GL_LINEAR_MIPMAP_LINEAR			0x2703

/* rhi.ImageLevel */
#define GL_RGB							0x1907
#define GL_RGB4							0x804F
#define GL_RGB5							0x8050
#define GL_RGB8							0x8051
#define GL_RGBA4						0x8056
#define GL_RGBA8						0x8058
#define GL_RGB_S3TC						0x83A0
#define GL_RGB4_S3TC					0x83A1

#endif
