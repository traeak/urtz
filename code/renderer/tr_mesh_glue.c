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
// tr_mesh_glue.c: what MD3 drawing (src/render/mesh.zig) needs from the rest
// of the renderer: the view, the world's fogs, shaders, skins, lighting,
// counters and ri.

#include "tr_local.h"

// Mirrored by MeshView in src/render/mesh.zig.
typedef struct {
	vec3_t	axis0;			// tr.viewParms.or.axis[0]
	vec3_t	origin;			// tr.viewParms.or.origin
	float	projection[16];	// tr.viewParms.projectionMatrix
	int		isPortal;
	int		rdflags;		// tr.refdef.rdflags
	int		numFogs;		// the world's, 0 with no world
	float	lodscale;		// r_lodscale
	int		lodbias;		// r_lodbias
	int		shadows;		// r_shadows
	int		numSkins;
} meshView_t;

void R_MeshView( meshView_t *v ) {
	VectorCopy( tr.viewParms.or.axis[0], v->axis0 );
	VectorCopy( tr.viewParms.or.origin, v->origin );
	Com_Memcpy( v->projection, tr.viewParms.projectionMatrix, sizeof( v->projection ) );
	v->isPortal = tr.viewParms.isPortal;
	v->rdflags = tr.refdef.rdflags;
	v->numFogs = tr.world ? tr.world->numfogs : 0;
	v->lodscale = r_lodscale->value;
	v->lodbias = r_lodbias->integer;
	v->shadows = r_shadows->integer;
	v->numSkins = tr.numSkins;
}

model_t *R_MeshModel( void ) {
	return tr.currentModel;
}

// The fog's bounds: mins, then maxs.
const vec3_t *R_MeshFogBounds( int i ) {
	return (const vec3_t *)tr.world->fogs[i].bounds;
}

// The md3 cull counters, in tr.pc's order: sphere in, clip, out; box in,
// clip, out.
int *R_MeshCounters( void ) {
	return &tr.pc.c_sphere_cull_md3_in;
}

shader_t *R_MeshShader( int handle ) {
	return R_GetShaderByHandle( handle );
}

shader_t *R_MeshModelShader( int index ) {
	return tr.shaders[index];
}

// 0: the default shader, 1: the stencil shadow's, 2: the projection
// shadow's.
shader_t *R_MeshSpecialShader( int which ) {
	switch ( which ) {
	case 1: return tr.shadowShader;
	case 2: return tr.projectionShadowShader;
	default: return tr.defaultShader;
	}
}

int R_MeshShaderOpaque( const shader_t *sh ) {
	return sh->sort == SS_OPAQUE;
}

int R_MeshShaderIsDefault( const shader_t *sh ) {
	return sh->defaultShader;
}

const char *R_MeshShaderName( const shader_t *sh ) {
	return sh->name;
}

skin_t *R_MeshSkin( int handle ) {
	return R_GetSkinByHandle( handle );
}

void R_MeshLighting( trRefEntity_t *ent ) {
	R_SetupEntityLighting( &tr.refdef, ent );
}

void R_MeshPrint( int level, const char *msg ) {
	ri.Printf( level, "%s", msg );
}
