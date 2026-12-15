/*
===========================================================================
Copyright (C) 1999-2005 Id Software, Inc.

This file is part of Quake III Arena source code.

Quake III Arena source code is free software; you can redistribute it
and/or modify it under the terms of the GNU General Public License as
published by the Free Software Foundation; either version 2 of the License,
or (at your option) any later version.
===========================================================================
*/
/*
** plat_glue.c
**
** Narrow C boundary for the Zig SDL3 platform layer (src/platform/).
**
** The Zig side owns everything that talks to SDL: window, GL context,
** keyboard/mouse/joystick, audio device. This file exposes just the engine
** state it needs (glConfig, cls.keyCatchers, cvar fields, Sys_QueEvent, dma)
** as plain functions, so the Zig code never has to mirror engine structs.
**
** The renderer-side GL setup that used to live in sdl_glimp.c (extension
** probing, chipset defaults) is kept here unchanged; it touches renderer
** globals, not SDL.
*/

#include "../renderer/tr_local.h"
#include "../client/client.h"
#include "../client/snd_local.h"
#include "linux_local.h"
#include "unix_glw.h"

#ifdef USE_ALTGAMMA
#include <X11/Xlib.h>
#include <X11/extensions/xf86vmode.h>
#endif

glwstate_t glw_state;

void *qwglGetProcAddress( char *symbol ); /* linux_qgl.c */

/* ------------------------------------------------------------------------
   cvars and events
------------------------------------------------------------------------ */

int         Glue_CvarInt( const cvar_t *cv )      { return cv ? cv->integer : 0; }
float       Glue_CvarFloat( const cvar_t *cv )    { return cv ? cv->value : 0.0f; }
const char *Glue_CvarString( const cvar_t *cv )   { return cv ? cv->string : ""; }
int         Glue_CvarModified( const cvar_t *cv ) { return cv ? cv->modified : 0; }
void        Glue_CvarClearModified( cvar_t *cv )  { if ( cv ) cv->modified = qfalse; }

int  Glue_KeyCatchers( void )   { return cls.keyCatchers; }
int  Glue_ConsoleActive( void ) { return ( cls.keyCatchers & KEYCATCH_CONSOLE ) != 0; }

void Glue_QueKey( int key, int down ) { Sys_QueEvent( 0, SE_KEY, key, down ? qtrue : qfalse, 0, NULL ); }
void Glue_QueChar( int ch )           { Sys_QueEvent( 0, SE_CHAR, ch, 0, 0, NULL ); }
void Glue_QueMouse( int dx, int dy )  { Sys_QueEvent( 0, SE_MOUSE, dx, dy, 0, NULL ); }

const char *Glue_WindowTitle( void )     { return CLIENT_WINDOW_TITLE; }
const char *Glue_DefaultGLDriver( void ) { return OPENGL_DRIVER_NAME; }

/* ------------------------------------------------------------------------
   renderer state
------------------------------------------------------------------------ */

int Glue_GetModeInfo( int mode, int *w, int *h, float *aspect )
{
	return R_GetModeInfo( w, h, aspect, mode );
}

void Glue_SetVideoConfig( int w, int h, float aspect, int fullscreen,
                          int colorbits, int depthbits, int stencilbits )
{
	glConfig.vidWidth     = w;
	glConfig.vidHeight    = h;
	glConfig.windowAspect = aspect;
	glConfig.isFullscreen = fullscreen ? qtrue : qfalse;
	glConfig.colorBits    = colorbits;
	glConfig.depthBits    = depthbits;
	glConfig.stencilBits  = stencilbits;
}

void Glue_GL_SetDeviceGamma( int supported )
{
	glConfig.deviceSupportsGamma = supported ? qtrue : qfalse;
}

void Glue_GL_ClearState( void )
{
	memset( &glConfig, 0, sizeof( glConfig ) );
	memset( &glState, 0, sizeof( glState ) );
}

void GLimp_LogComment( char *comment )
{
	if ( glw_state.log_fp )
		fprintf( glw_state.log_fp, "%s", comment );
}

static const char *Q_stristr( const char *s, const char *find )
{
	char c, sc;
	size_t len;

	if ( ( c = *find++ ) != 0 ) {
		if ( c >= 'a' && c <= 'z' )
			c -= ( 'a' - 'A' );
		len = strlen( find );
		do {
			do {
				if ( ( sc = *s++ ) == 0 )
					return NULL;
				if ( sc >= 'a' && sc <= 'z' )
					sc -= ( 'a' - 'A' );
			} while ( sc != c );
		} while ( Q_stricmpn( s, find, len ) != 0 );
		s--;
	}
	return s;
}

/* Returns qfalse if the context is software Mesa and r_allowSoftwareGL is off. */
int Glue_GL_CheckSoftware( const char *drivername )
{
	cvar_t *allow = ri.Cvar_Get( "r_allowSoftwareGL", "0", CVAR_LATCH );
	const char *renderer = (const char *)qglGetString( GL_RENDERER );

	ri.Printf( PRINT_ALL, "GL_RENDERER: %s\n", renderer ? renderer : "(null)" );
	if ( !renderer )
		return qfalse;

	if ( Q_stristr( renderer, "llvmpipe" ) || Q_stristr( renderer, "softpipe" ) )
		ri.Printf( PRINT_ALL, "WARNING: software OpenGL renderer (%s), expect low frame rates\n", renderer );

	if ( !Q_stricmp( renderer, "Mesa X11" ) || !Q_stricmp( renderer, "Mesa GLX Indirect" ) ) {
		if ( !allow->integer ) {
			ri.Printf( PRINT_ALL, "\n\n***********************************************************\n" );
			ri.Printf( PRINT_ALL, " You are using software OpenGL (no hardware acceleration)!\n" );
			ri.Printf( PRINT_ALL, " Driver used: %s\n", drivername );
			ri.Printf( PRINT_ALL, " If this is intentional, add\n" );
			ri.Printf( PRINT_ALL, "       \"+set r_allowSoftwareGL 1\"\n" );
			ri.Printf( PRINT_ALL, " to the command line when starting the game.\n" );
			ri.Printf( PRINT_ALL, "***********************************************************\n" );
			return qfalse;
		}
		ri.Printf( PRINT_ALL, "...using software OpenGL (r_allowSoftwareGL==1).\n" );
	}
	return qtrue;
}

static void GLW_InitExtensions( void )
{
	if ( !r_allowExtensions->integer ) {
		ri.Printf( PRINT_ALL, "*** IGNORING OPENGL EXTENSIONS ***\n" );
		return;
	}

	ri.Printf( PRINT_ALL, "Initializing OpenGL extensions\n" );

	// GL_S3_s3tc
	glConfig.textureCompression = TC_NONE;
	if ( Q_stristr( glConfig.extensions_string, "GL_S3_s3tc" ) ) {
		if ( r_ext_compressed_textures->value ) {
			glConfig.textureCompression = TC_S3TC;
			ri.Printf( PRINT_ALL, "...using GL_S3_s3tc\n" );
		} else {
			ri.Printf( PRINT_ALL, "...ignoring GL_S3_s3tc\n" );
		}
	} else {
		ri.Printf( PRINT_ALL, "...GL_S3_s3tc not found\n" );
	}

	// GL_EXT_texture_env_add
	glConfig.textureEnvAddAvailable = qfalse;
	if ( Q_stristr( glConfig.extensions_string, "EXT_texture_env_add" ) ) {
		if ( r_ext_texture_env_add->integer ) {
			glConfig.textureEnvAddAvailable = qtrue;
			ri.Printf( PRINT_ALL, "...using GL_EXT_texture_env_add\n" );
		} else {
			ri.Printf( PRINT_ALL, "...ignoring GL_EXT_texture_env_add\n" );
		}
	} else {
		ri.Printf( PRINT_ALL, "...GL_EXT_texture_env_add not found\n" );
	}

	// GL_ARB_multitexture
	qglMultiTexCoord2fARB = NULL;
	qglActiveTextureARB = NULL;
	qglClientActiveTextureARB = NULL;
	if ( Q_stristr( glConfig.extensions_string, "GL_ARB_multitexture" ) ) {
		if ( r_ext_multitexture->value ) {
			qglMultiTexCoord2fARB = ( PFNGLMULTITEXCOORD2FARBPROC ) qwglGetProcAddress( "glMultiTexCoord2fARB" );
			qglActiveTextureARB = ( PFNGLACTIVETEXTUREARBPROC ) qwglGetProcAddress( "glActiveTextureARB" );
			qglClientActiveTextureARB = ( PFNGLCLIENTACTIVETEXTUREARBPROC ) qwglGetProcAddress( "glClientActiveTextureARB" );

			if ( qglActiveTextureARB ) {
				GLint glint = 0;
				qglGetIntegerv( GL_MAX_ACTIVE_TEXTURES_ARB, &glint );
				glConfig.maxActiveTextures = (int) glint;
				if ( glConfig.maxActiveTextures > 1 ) {
					ri.Printf( PRINT_ALL, "...using GL_ARB_multitexture\n" );
				} else {
					qglMultiTexCoord2fARB = NULL;
					qglActiveTextureARB = NULL;
					qglClientActiveTextureARB = NULL;
					ri.Printf( PRINT_ALL, "...not using GL_ARB_multitexture, < 2 texture units\n" );
				}
			}
		} else {
			ri.Printf( PRINT_ALL, "...ignoring GL_ARB_multitexture\n" );
		}
	} else {
		ri.Printf( PRINT_ALL, "...GL_ARB_multitexture not found\n" );
	}

	// GL_EXT_compiled_vertex_array
	if ( Q_stristr( glConfig.extensions_string, "GL_EXT_compiled_vertex_array" ) ) {
		if ( r_ext_compiled_vertex_array->value ) {
			ri.Printf( PRINT_ALL, "...using GL_EXT_compiled_vertex_array\n" );
			qglLockArraysEXT = ( void ( APIENTRY * )( GLint, GLint ) ) qwglGetProcAddress( "glLockArraysEXT" );
			qglUnlockArraysEXT = ( void ( APIENTRY * )( void ) ) qwglGetProcAddress( "glUnlockArraysEXT" );
			if ( !qglLockArraysEXT || !qglUnlockArraysEXT )
				ri.Error( ERR_FATAL, "bad getprocaddress" );
		} else {
			ri.Printf( PRINT_ALL, "...ignoring GL_EXT_compiled_vertex_array\n" );
		}
	} else {
		ri.Printf( PRINT_ALL, "...GL_EXT_compiled_vertex_array not found\n" );
	}

	textureFilterAnisotropic = qfalse;
	if ( strstr( glConfig.extensions_string, "GL_EXT_texture_filter_anisotropic" ) ) {
		if ( r_ext_texture_filter_anisotropic->integer ) {
			qglGetIntegerv( GL_MAX_TEXTURE_MAX_ANISOTROPY_EXT, (GLint *)&maxAnisotropy );
			if ( maxAnisotropy <= 0 ) {
				ri.Printf( PRINT_ALL, "...GL_EXT_texture_filter_anisotropic not properly supported!\n" );
				maxAnisotropy = 0;
			} else {
				ri.Printf( PRINT_ALL, "...using GL_EXT_texture_filter_anisotropic (max: %i)\n", maxAnisotropy );
				textureFilterAnisotropic = qtrue;
			}
		} else {
			ri.Printf( PRINT_ALL, "...ignoring GL_EXT_texture_filter_anisotropic\n" );
		}
	} else {
		ri.Printf( PRINT_ALL, "...GL_EXT_texture_filter_anisotropic not found\n" );
	}
}

/* Everything GLimp_Init did after a context existed: config strings,
   first-run defaults, extensions. */
void Glue_GL_FinishInit( void )
{
	cvar_t *lastValidRenderer = ri.Cvar_Get( "r_lastValidRenderer", "(uninitialized)", CVAR_ARCHIVE );
	size_t len;

	ri.Cvar_Set( "r_previousglDriver", r_glDriver->string );

	glConfig.driverType = GLDRV_ICD;
	glConfig.hardwareType = GLHW_GENERIC;

	Q_strncpyz( glConfig.vendor_string, (char *) qglGetString( GL_VENDOR ), sizeof( glConfig.vendor_string ) );
	Q_strncpyz( glConfig.renderer_string, (char *) qglGetString( GL_RENDERER ), sizeof( glConfig.renderer_string ) );
	len = strlen( glConfig.renderer_string );
	if ( len && glConfig.renderer_string[len - 1] == '\n' )
		glConfig.renderer_string[len - 1] = 0;
	Q_strncpyz( glConfig.version_string, (char *) qglGetString( GL_VERSION ), sizeof( glConfig.version_string ) );
	Q_strncpyz( glConfig.extensions_string, (char *) qglGetString( GL_EXTENSIONS ), sizeof( glConfig.extensions_string ) );

	// First run on this renderer: reset to sane defaults.
	if ( Q_stricmp( lastValidRenderer->string, glConfig.renderer_string ) ) {
		ri.Cvar_Set( "r_textureMode", "GL_LINEAR_MIPMAP_NEAREST" );
		ri.Cvar_Set( "r_picmip", "1" );
	}
	ri.Cvar_Set( "r_lastValidRenderer", glConfig.renderer_string );

	GLW_InitExtensions();
}

/* ------------------------------------------------------------------------
   X11 hardware gamma (SDL3 has no gamma-ramp API). Only used when SDL is
   running on the x11 video driver; Wayland gets deviceSupportsGamma = 0 and
   the renderer bakes r_gamma into textures instead.
------------------------------------------------------------------------ */

#ifdef USE_ALTGAMMA
static Display *gammaDisp;
static int gammaScreen;
static XF86VidModeGamma origGamma;
#endif

int Glue_AltGammaInit( void )
{
#ifdef USE_ALTGAMMA
	if ( gammaDisp )
		return 1;
	gammaDisp = XOpenDisplay( NULL );
	if ( !gammaDisp )
		return 0;
	gammaScreen = DefaultScreen( gammaDisp );
	if ( !XF86VidModeGetGamma( gammaDisp, gammaScreen, &origGamma ) ) {
		XCloseDisplay( gammaDisp );
		gammaDisp = NULL;
		return 0;
	}
	return 1;
#else
	return 0;
#endif
}

void Glue_AltGammaSet( float g )
{
#ifdef USE_ALTGAMMA
	XF86VidModeGamma gamma;
	if ( !gammaDisp )
		return;
	gamma.red = gamma.green = gamma.blue = g;
	XF86VidModeSetGamma( gammaDisp, gammaScreen, &gamma );
	XF86VidModeGetGamma( gammaDisp, gammaScreen, &gamma );
	Com_Printf( "XF86VidModeSetGamma: %.3f, %.3f, %.3f.\n", gamma.red, gamma.green, gamma.blue );
#endif
}

void Glue_AltGammaRestore( void )
{
#ifdef USE_ALTGAMMA
	if ( !gammaDisp )
		return;
	XF86VidModeSetGamma( gammaDisp, gammaScreen, &origGamma );
	XCloseDisplay( gammaDisp );
	gammaDisp = NULL;
#endif
}

/* ------------------------------------------------------------------------
   sound DMA
------------------------------------------------------------------------ */

void Glue_DmaSetup( int samplebits, int channels, int samples, int speed, void *buffer )
{
	dma.samplebits = samplebits;
	dma.channels = channels;
	dma.samples = samples;
	dma.submission_chunk = 1;
	dma.speed = speed;
	dma.buffer = buffer;
}

void Glue_DmaClear( void )
{
	dma.buffer = NULL;
}

#ifdef Snd_Memset
#undef Snd_Memset
#endif
void Snd_Memset( void *dest, const int val, const size_t count )
{
	Com_Memset( dest, val, count );
}

/*
=================
Glue_GPU_FinishInit

r_renderer gpu: fill glConfig for the SDL GPU backend (no GL context) and
make the remaining qgl* calls harmless.
=================
*/
void Glue_GPU_FinishInit( const char *gpuDriver )
{
	cvar_t *lastValidRenderer = ri.Cvar_Get( "r_lastValidRenderer", "(uninitialized)", CVAR_ARCHIVE );

	ri.Cvar_Set( "r_previousglDriver", r_glDriver->string );

	glConfig.driverType = GLDRV_ICD;
	glConfig.hardwareType = GLHW_GENERIC;
	Q_strncpyz( glConfig.vendor_string, "SDL", sizeof( glConfig.vendor_string ) );
	Com_sprintf( glConfig.renderer_string, sizeof( glConfig.renderer_string ), "SDL GPU (%s)", gpuDriver );
	Q_strncpyz( glConfig.version_string, "SDL3 GPU", sizeof( glConfig.version_string ) );
	glConfig.extensions_string[0] = 0;

	if ( Q_stricmp( lastValidRenderer->string, glConfig.renderer_string ) ) {
		ri.Cvar_Set( "r_textureMode", "GL_LINEAR_MIPMAP_NEAREST" );
		ri.Cvar_Set( "r_picmip", "1" );
	}
	ri.Cvar_Set( "r_lastValidRenderer", glConfig.renderer_string );

	// what the shader backend provides
	glConfig.textureCompression = TC_NONE;
	glConfig.textureEnvAddAvailable = qtrue;
	glConfig.maxActiveTextures = 2;
	maxAnisotropy = 16;
	textureFilterAnisotropic = r_ext_texture_filter_anisotropic->integer ? qtrue : qfalse;

	QGL_InitNull();
}
