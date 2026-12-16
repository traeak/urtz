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
// tr_model_glue.c: what the model loader (src/render/model.zig) needs from
// the rest of the renderer: the model table in tr, shaders, files, the hunk
// and ri; and RE_BeginRegistration, which is all renderer.

#include "tr_local.h"

model_t **R_ModelTable( void ) {
	return tr.models;
}

int *R_ModelCount( void ) {
	return &tr.numModels;
}

// A shader for a model surface: its index, or 0 for the default shader.
int R_ModelShaderIndex( const char *name ) {
	shader_t *sh = R_FindShader( name, LIGHTMAP_NONE, qtrue );
	return sh->defaultShader ? 0 : sh->index;
}

void *R_ModelAlloc( int size ) {
	return ri.Hunk_Alloc( size, h_low );
}

// The file's length, or -1 with *buf NULL.
int R_ModelReadFile( const char *name, void **buf ) {
	return ri.FS_ReadFile( name, buf );
}

void R_ModelFreeFile( void *buf ) {
	ri.FS_FreeFile( buf );
}

void R_ModelPrint( int level, const char *msg ) {
	ri.Printf( level, "%s", msg );
}

void R_ModelComPrint( const char *msg ) {
	Com_Printf( "%s", msg );
}

void R_ModelError( const char *msg ) {
	ri.Error( ERR_DROP, "%s", msg );
}

/*
** RE_BeginRegistration
*/
void RE_BeginRegistration( glconfig_t *glconfigOut ) {

	R_Init();

	*glconfigOut = glConfig;

	R_SyncRenderThread();

	tr.viewCluster = -1;		// force markleafs to regenerate
	R_ClearFlares();
	RE_ClearScene();

	tr.registered = qtrue;

	// NOTE: this sucks, for some reason the first stretch pic is never drawn
	// without this we'd see a white flash on a level load because the very
	// first time the level shot would not be drawn
	RE_StretchPic(0, 0, 0, 0, 0, 0, 1, 1, 0);
}
