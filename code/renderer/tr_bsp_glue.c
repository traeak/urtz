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
// tr_bsp_glue.c: what the world map loader (src/render/bsp.zig) needs from
// the rest of the renderer: tr, shaders, cvars, images, models and ri.
// The loader itself holds no renderer state but s_worldData.

#include "tr_local.h"

// Mirrored in src/render/bsp.zig.
typedef struct {
	int			lightShift;		// r_mapOverBrightBits - tr.overbrightBits
	int			vertexLight;	// r_vertexLight, or hardware that needs it
	int			lightmapMode;	// r_lightmap
	const byte	*externalVis;	// from RE_SetWorldVisData
} bspSettings_t;

void R_BspBegin( bspSettings_t *s ) {
	if ( tr.worldMapLoaded ) {
		ri.Error( ERR_DROP, "ERROR: attempted to redundantly load world map\n" );
	}

	// set default sun direction to be used if it isn't
	// overridden by a shader
	tr.sunDirection[0] = 0.45f;
	tr.sunDirection[1] = 0.3f;
	tr.sunDirection[2] = 0.9f;

	VectorNormalize( tr.sunDirection );

	tr.worldMapLoaded = qtrue;

	s->lightShift = r_mapOverBrightBits->integer - tr.overbrightBits;
	s->vertexLight = r_vertexLight->integer || glConfig.hardwareType == GLHW_PERMEDIA2;
	s->lightmapMode = r_lightmap->integer;
	s->externalVis = tr.externalVisData;
}

// Clears tr.world, so that if the level fails to load the next try will
// not look at the partially loaded version; or sets it once it has loaded.
void R_BspSetWorld( world_t *w ) {
	tr.world = w;
}

void RE_SetWorldVisData( const byte *vis ) {
	tr.externalVisData = vis;
}

void *R_BspAlloc( int size ) {
	return ri.Hunk_Alloc( size, h_low );
}

int R_BspReadFile( const char *name, void **buffer ) {
	return ri.FS_ReadFile( name, buffer );
}

void R_BspFreeFile( void *buffer ) {
	ri.FS_FreeFile( buffer );
}

void R_BspError( const char *msg ) {
	ri.Error( ERR_DROP, "%s", msg );
}

void R_BspPrint( int warning, const char *msg ) {
	ri.Printf( warning ? PRINT_WARNING : PRINT_ALL, "%s", msg );
}

// Lightmaps: about to upload textures.
void R_BspSetNumLightmaps( int n ) {
	R_SyncRenderThread();
	tr.numLightmaps = n;
}

void R_BspLightmap( int i, const byte *rgba ) {
	tr.lightmaps[i] = R_CreateImage( va( "*lightmap%d", i ), rgba, 128, 128, qfalse, qfalse, GL_CLAMP );
}

// ShaderForShaderNum, from the shader's (terminated) name, and
// r_singleShader as its callers applied it.
shader_t *R_BspShader( const char *name, int lightmapNum ) {
	shader_t	*shader;

	if ( r_vertexLight->integer || glConfig.hardwareType == GLHW_PERMEDIA2 ) {
		lightmapNum = LIGHTMAP_BY_VERTEX;
	}

	if ( r_fullbright->integer ) {
		lightmapNum = LIGHTMAP_WHITEIMAGE;
	}

	shader = R_FindShader( name, lightmapNum, qtrue );

	// if the shader had errors, just use default shader
	if ( shader->defaultShader ) {
		shader = tr.defaultShader;
	}

	if ( r_singleShader->integer && !shader->isSky ) {
		shader = tr.defaultShader;
	}
	return shader;
}

shader_t *R_BspDefaultShader( void ) {
	return tr.defaultShader;
}

// A fog's parameters from its shader.
void R_BspFog( const char *name, fog_t *out ) {
	shader_t	*shader;
	float		d;

	shader = R_FindShader( name, LIGHTMAP_NONE, qtrue );

	out->parms = shader->fogParms;

	out->colorInt = ColorBytes4 ( shader->fogParms.color[0] * tr.identityLight,
		                          shader->fogParms.color[1] * tr.identityLight,
		                          shader->fogParms.color[2] * tr.identityLight, 1.0 );

	d = shader->fogParms.depthForOpaque < 1 ? 1 : shader->fogParms.depthForOpaque;
	out->tcScale = 1.0f / ( d * 8 );
}

// The model "*i" for an inline model; false when there is no room.
qboolean R_BspSubmodel( int i, bmodel_t *bmodel ) {
	model_t *model;

	model = R_AllocModel();
	if ( !model ) {
		return qfalse;
	}
	model->type = MOD_BRUSH;
	model->bmodel = bmodel;
	Com_sprintf( model->name, sizeof( model->name ), "*%d", i );
	return qtrue;
}

// The worldspawn keys: shader remapping and the light grid's size, read
// from (a copy of) the entity string.
void R_BspWorldspawn( char *p, vec3_t lightGridSize ) {
	char *token, *s;
	char keyname[MAX_TOKEN_CHARS];
	char value[MAX_TOKEN_CHARS];

	token = COM_ParseExt( &p, qtrue );
	if (!*token || *token != '{') {
		return;
	}

	// only parse the world spawn
	while ( 1 ) {
		// parse key
		token = COM_ParseExt( &p, qtrue );

		if ( !*token || *token == '}' ) {
			break;
		}
		Q_strncpyz(keyname, token, sizeof(keyname));

		// parse value
		token = COM_ParseExt( &p, qtrue );

		if ( !*token || *token == '}' ) {
			break;
		}
		Q_strncpyz(value, token, sizeof(value));

		// check for remapping of shaders for vertex lighting
		s = "vertexremapshader";
		if (!Q_strncmp(keyname, s, strlen(s)) ) {
			s = strchr(value, ';');
			if (!s) {
				ri.Printf( PRINT_WARNING, "WARNING: no semi colon in vertexshaderremap '%s'\n", value );
				break;
			}
			*s++ = 0;
			if (r_vertexLight->integer) {
				R_RemapShader(value, s, "0");
			}
			continue;
		}
		// check for remapping of shaders
		s = "remapshader";
		if (!Q_strncmp(keyname, s, strlen(s)) ) {
			s = strchr(value, ';');
			if (!s) {
				ri.Printf( PRINT_WARNING, "WARNING: no semi colon in shaderremap '%s'\n", value );
				break;
			}
			*s++ = 0;
			R_RemapShader(value, s, "0");
			continue;
		}
		// check for a different grid size
		if (!Q_stricmp(keyname, "gridsize")) {
			sscanf(value, "%f %f %f", &lightGridSize[0], &lightGridSize[1], &lightGridSize[2] );
			continue;
		}
	}
}

extern world_t s_worldData;

/*
=================
R_GetEntityToken
=================
*/
qboolean R_GetEntityToken( char *buffer, int size ) {
	const char	*s;

	s = COM_Parse( &s_worldData.entityParsePoint );
	Q_strncpyz( buffer, s, size );
	if ( !s_worldData.entityParsePoint || !s[0] ) {
		s_worldData.entityParsePoint = s_worldData.entityString;
		return qfalse;
	} else {
		return qtrue;
	}
}
