/*
===========================================================================
Copyright (C) 1999-2005 Id Software, Inc.

This file is part of Quake III Arena source code.

Quake III Arena source code is free software; you can redistribute it
and/or modify it under the terms of the GNU General Public License as
published by the Free Software Foundation; either version 2 of the License,
or (at your option) any later version.

Quake III Arena source code is distributed in the hope that it will be
useful, but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with Quake III Arena source code; if not, write to the Free Software
Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA  02110-1301  USA
===========================================================================
*/
// tr_shader_glue.c: what the shader system (src/render/shader.zig) needs
// from the rest of the renderer: tr, cvars, glConfig, images, cinematics,
// the sky, the render command list and ri.  The shader system keeps its own
// state; the shaders themselves live in tr.shaders and tr.sortedShaders.

#include "tr_local.h"

// Mirrored in src/render/shader.zig.
typedef struct {
	int		ignoreFastPath;		// r_ignoreFastPath
	int		detailTextures;		// r_detailTextures
	int		vertexLight;		// r_vertexLight && !r_uiFullScreen, or hardware that needs it
	int		smp;				// r_smp
	int		printShaders;		// r_printShaders
	int		voodoo;				// glConfig.driverType == GLDRV_VOODOO
	int		textureEnvAdd;		// glConfig.textureEnvAddAvailable
	int		multitexture;		// glConfig.maxActiveTextures > 1
	int		numLightmaps;		// tr.numLightmaps
} shaderSettings_t;

void R_ShaderSettings( shaderSettings_t *s ) {
	s->ignoreFastPath = r_ignoreFastPath->integer;
	s->detailTextures = r_detailTextures->integer;
	s->vertexLight = ( r_vertexLight->integer && !r_uiFullScreen->integer ) || glConfig.hardwareType == GLHW_PERMEDIA2;
	s->smp = r_smp->integer;
	s->printShaders = r_printShaders->integer;
	s->voodoo = glConfig.driverType == GLDRV_VOODOO;
	s->textureEnvAdd = glConfig.textureEnvAddAvailable;
	s->multitexture = glConfig.maxActiveTextures > 1;
	s->numLightmaps = tr.numLightmaps;
}

// The renderer's own images: 0 white, 1 default, 2 lightmap n, 3 the
// cinematic scratch image n (NULL out of range).
image_t *R_ShaderImage( int which, int n ) {
	switch ( which ) {
	case 0:
		return tr.whiteImage;
	case 1:
		return tr.defaultImage;
	case 2:
		return n >= 0 && n < tr.numLightmaps && n < MAX_LIGHTMAPS ? tr.lightmaps[n] : NULL;
	default:
		return n >= 0 && n < (int)( sizeof( tr.scratchImage ) / sizeof( tr.scratchImage[0] ) ) ? tr.scratchImage[n] : NULL;
	}
}

int R_ShaderImageTMU( const image_t *image ) {
	return image->TMU;
}

image_t *R_ShaderFindImage( const char *name, int mipmap, int allowPicmip, int clamp ) {
	return R_FindImageFile( (char *)name, mipmap, allowPicmip, clamp ? GL_CLAMP : GL_REPEAT );
}

// One side of a skybox: <box>_<suffix>.tga, the outer box clamped to edge
// where GL has it, the inner repeated.
image_t *R_ShaderSkyImage( const char *box, const char *suffix, int outer ) {
	char	pathname[MAX_QPATH];

	Com_sprintf( pathname, sizeof( pathname ), "%s_%s.tga", box, suffix );
	if ( !outer ) {
		return R_FindImageFile( pathname, qtrue, qtrue, GL_REPEAT );
	}
#ifdef GL_CLAMP_TO_EDGE
	return R_FindImageFile( pathname, qtrue, qtrue, GL_CLAMP_TO_EDGE );
#else
	return R_FindImageFile( pathname, qtrue, qtrue, GL_CLAMP );
#endif
}

int R_ShaderPlayCinematic( const char *name ) {
	return ri.CIN_PlayCinematic( name, 0, 0, 256, 256, ( CIN_loop | CIN_silent | CIN_shader ) );
}

// q3map_sun: the light's color and intensity, and its direction in degrees.
void R_ShaderSun( const float color[3], float intensity, float degrees1, float degrees2 ) {
	float	a, b;

	VectorCopy( color, tr.sunLight );
	VectorNormalize( tr.sunLight );
	VectorScale( tr.sunLight, intensity, tr.sunLight );

	a = degrees1 / 180 * M_PI;
	b = degrees2 / 180 * M_PI;

	tr.sunDirection[0] = cos( a ) * cos( b );
	tr.sunDirection[1] = sin( a ) * cos( b );
	tr.sunDirection[2] = sin( b );
}

// tr.shaders (or tr.sortedShaders) and tr.numShaders.
shader_t **R_ShaderTable( int sorted ) {
	return sorted ? tr.sortedShaders : tr.shaders;
}

int *R_ShaderCount( void ) {
	return &tr.numShaders;
}

// 0 tr.defaultShader, 1 shadowShader, 2 projectionShadowShader,
// 3 flareShader, 4 sunShader.
shader_t **R_ShaderSpecial( int which ) {
	switch ( which ) {
	case 0:
		return &tr.defaultShader;
	case 1:
		return &tr.shadowShader;
	case 2:
		return &tr.projectionShadowShader;
	case 3:
		return &tr.flareShader;
	default:
		return &tr.sunShader;
	}
}

/*
=============
R_ShaderFixCommands (FixRenderCommandList)
https://zerowing.idsoftware.com/bugzilla/show_bug.cgi?id=493
Arnout: this is a nasty issue. Shaders can be registered after drawsurfaces are generated
but before the frame is rendered. This will, for the duration of one frame, cause drawsurfaces
to be rendered with bad shaders. To fix this, need to go through all render commands and fix
sortedIndex.

(The entity number is put back at its place in the sort; it went in
unshifted, over the fog number.)
==============
*/
void R_ShaderFixCommands( int newShader ) {
	renderCommandList_t	*cmdList = &backEndData[tr.smpFrame]->commands;

	if( cmdList ) {
		const void *curCmd = cmdList->cmds;

		while ( 1 ) {
			switch ( *(const int *)curCmd ) {
			case RC_SET_COLOR:
				{
				const setColorCommand_t *sc_cmd = (const setColorCommand_t *)curCmd;
				curCmd = (const void *)(sc_cmd + 1);
				break;
				}
			case RC_STRETCH_PIC:
				{
				const stretchPicCommand_t *sp_cmd = (const stretchPicCommand_t *)curCmd;
				curCmd = (const void *)(sp_cmd + 1);
				break;
				}
			case RC_DRAW_SURFS:
				{
				int i;
				drawSurf_t	*drawSurf;
				shader_t	*shader;
				int			fogNum;
				int			entityNum;
				int			dlightMap;
				int			sortedIndex;
				const drawSurfsCommand_t *ds_cmd =  (const drawSurfsCommand_t *)curCmd;

				for( i = 0, drawSurf = ds_cmd->drawSurfs; i < ds_cmd->numDrawSurfs; i++, drawSurf++ ) {
					R_DecomposeSort( drawSurf->sort, &entityNum, &shader, &fogNum, &dlightMap );
					sortedIndex = (( drawSurf->sort >> QSORT_SHADERNUM_SHIFT ) & (MAX_SHADERS-1));
					if( sortedIndex >= newShader ) {
						sortedIndex++;
						drawSurf->sort = (sortedIndex << QSORT_SHADERNUM_SHIFT) | ( entityNum << QSORT_ENTITYNUM_SHIFT ) | ( fogNum << QSORT_FOGNUM_SHIFT ) | (int)dlightMap;
					}
				}
				curCmd = (const void *)(ds_cmd + 1);
				break;
				}
			case RC_DRAW_BUFFER:
				{
				const drawBufferCommand_t *db_cmd = (const drawBufferCommand_t *)curCmd;
				curCmd = (const void *)(db_cmd + 1);
				break;
				}
			case RC_SWAP_BUFFERS:
				{
				const swapBuffersCommand_t *sb_cmd = (const swapBuffersCommand_t *)curCmd;
				curCmd = (const void *)(sb_cmd + 1);
				break;
				}
			case RC_END_OF_LIST:
			default:
				return;
			}
		}
	}
}

void *R_ShaderAlloc( int size ) {
	return ri.Hunk_Alloc( size, h_low );
}

void R_ShaderPrint( int level, const char *msg ) {
	ri.Printf( level, "%s", msg );
}

void R_ShaderComPrint( const char *msg ) {
	Com_Printf( "%s", msg );
}

void R_ShaderError( const char *msg ) {
	ri.Error( ERR_DROP, "%s", msg );
}

int R_ShaderArgc( void ) {
	return ri.Cmd_Argc();
}

char **R_ShaderListFiles( int *count ) {
	return ri.FS_ListFiles( "scripts", ".shader", count );
}

void R_ShaderFreeFileList( char **list ) {
	ri.FS_FreeFileList( list );
}

// Reads scripts/<listed>; the name it was read as goes to filename.
int R_ShaderReadScript( const char *listed, char **buffer, char filename[MAX_QPATH] ) {
	Com_sprintf( filename, MAX_QPATH, "scripts/%s", listed );
	ri.Printf( PRINT_DEVELOPER, "...loading '%s'\n", filename );
	return ri.FS_ReadFile( filename, (void **)buffer );
}

void R_ShaderFreeFile( char *buffer ) {
	ri.FS_FreeFile( buffer );
}
