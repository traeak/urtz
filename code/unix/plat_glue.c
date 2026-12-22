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
** The Zig side owns everything that talks to SDL: window, GPU device,
** keyboard/mouse/joystick, audio device. This file exposes just the engine
** state it needs (glConfig, cls.keyCatchers, cvar fields, Sys_QueEvent, dma)
** as plain functions, so the Zig code never has to mirror engine structs.
*/

#include "../renderer/tr_local.h"
#include "../client/client.h"
#include "../client/snd_local.h"
#include "linux_local.h"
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

const char *Glue_WindowTitle( void ) { return CLIENT_WINDOW_TITLE; }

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

void Glue_ClearState( void )
{
	memset( &glConfig, 0, sizeof( glConfig ) );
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

Fill glConfig, which the game's QVMs read too, for the SDL GPU backend.
=================
*/
void Glue_GPU_FinishInit( const char *gpuDriver )
{
	cvar_t *lastValidRenderer = ri.Cvar_Get( "r_lastValidRenderer", "(uninitialized)", CVAR_ARCHIVE );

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
	// 2 or more is how much, for the menu, which can only change one cvar
	if ( r_ext_texture_filter_anisotropic->integer > 1 ) {
		ri.Cvar_Set( "r_ext_max_anisotropy", r_ext_texture_filter_anisotropic->string );
	}
	glConfig.deviceSupportsGamma = qtrue;	// the present shader's ramps
}
