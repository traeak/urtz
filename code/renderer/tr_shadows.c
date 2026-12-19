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
#include "tr_local.h"


/*

  for a projection shadow:

  point[x] += light vector * ( z - shadow plane )
  point[y] +=
  point[z] = shadow plane

  1 0 light[x] / light[z]

*/

typedef struct {
	int		i2;
	int		facing;
} edgeDef_t;

#define	MAX_EDGE_DEFS	32

static	edgeDef_t	edgeDefs[SHADER_MAX_VERTEXES][MAX_EDGE_DEFS];
static	int			numEdgeDefs[SHADER_MAX_VERTEXES];
static	int			facing[SHADER_MAX_INDEXES/3];

// every edge of every triangle, two triangles each
static	glIndex_t	shadowIndexes[SHADER_MAX_INDEXES*6];

void R_AddEdgeDef( int i1, int i2, int facing ) {
	int		c;

	c = numEdgeDefs[ i1 ];
	if ( c == MAX_EDGE_DEFS ) {
		return;		// overflow
	}
	edgeDefs[ i1 ][ c ].i2 = i2;
	edgeDefs[ i1 ][ c ].facing = facing;

	numEdgeDefs[ i1 ]++;
}

/*
=================
RB_ShadowSides

The sides of the shadow volume, from the silhouette edges out to the
vertexes projected away from the light.
=================
*/
static int RB_ShadowSides( glIndex_t *out ) {
	int		i, j, k;
	int		i2, hit, n;

	n = 0;
	for ( i = 0 ; i < tess.numVertexes ; i++ ) {
		for ( j = 0 ; j < numEdgeDefs[ i ] ; j++ ) {
			if ( !edgeDefs[ i ][ j ].facing ) {
				continue;
			}

			// not a silhouette edge if another triangle facing the
			// light has it the other way around
			hit = 0;
			i2 = edgeDefs[ i ][ j ].i2;
			for ( k = 0 ; k < numEdgeDefs[ i2 ] ; k++ ) {
				if ( edgeDefs[ i2 ][ k ].i2 == i && edgeDefs[ i2 ][ k ].facing ) {
					hit++;
				}
			}
			if ( hit ) {
				continue;
			}

			out[ n + 0 ] = i;
			out[ n + 1 ] = i + tess.numVertexes;
			out[ n + 2 ] = i2;
			out[ n + 3 ] = i2;
			out[ n + 4 ] = i + tess.numVertexes;
			out[ n + 5 ] = i2 + tess.numVertexes;
			n += 6;
		}
	}
	return n;
}

/*
=================
RB_ShadowTessEnd

triangleFromEdge[ v1 ][ v2 ]


  set triangle from edge( v1, v2, tri )
  if ( facing[ triangleFromEdge[ v1 ][ v2 ] ] && !facing[ triangleFromEdge[ v2 ][ v1 ] ) {
  }
=================
*/
void RB_ShadowTessEnd( void ) {
	int		i;
	int		numTris;
	vec3_t	lightDir;

	// we can only do this if we have enough space in the vertex buffers
	if ( tess.numVertexes >= SHADER_MAX_VERTEXES / 2 ) {
		return;
	}

	if ( glConfig.stencilBits < 4 ) {
		return;
	}

	VectorCopy( backEnd.currentEntity->lightDir, lightDir );

	// project vertexes away from light direction
	for ( i = 0 ; i < tess.numVertexes ; i++ ) {
		VectorMA( tess.xyz[i], -512, lightDir, tess.xyz[i+tess.numVertexes] );
	}

	// decide which triangles face the light
	Com_Memset( numEdgeDefs, 0, 4 * tess.numVertexes );

	numTris = tess.numIndexes / 3;
	for ( i = 0 ; i < numTris ; i++ ) {
		int		i1, i2, i3;
		vec3_t	d1, d2, normal;
		float	*v1, *v2, *v3;
		float	d;

		i1 = tess.indexes[ i*3 + 0 ];
		i2 = tess.indexes[ i*3 + 1 ];
		i3 = tess.indexes[ i*3 + 2 ];

		v1 = tess.xyz[ i1 ];
		v2 = tess.xyz[ i2 ];
		v3 = tess.xyz[ i3 ];

		VectorSubtract( v2, v1, d1 );
		VectorSubtract( v3, v1, d2 );
		CrossProduct( d1, d2, normal );

		d = DotProduct( normal, lightDir );
		if ( d > 0 ) {
			facing[ i ] = 1;
		} else {
			facing[ i ] = 0;
		}

		// create the edges
		R_AddEdgeDef( i1, i2, facing[ i ] );
		R_AddEdgeDef( i2, i3, facing[ i ] );
		R_AddEdgeDef( i3, i1, facing[ i ] );
	}

	// draw the silhouette edges

	rhiDraw_t	d;

	Com_Memset( &d, 0, sizeof( d ) );
	d.source = RHI_SRC_SHADOW;
	d.stateBits = GLS_SRCBLEND_ONE | GLS_DSTBLEND_ZERO;
	d.numVertexes = tess.numVertexes * 2;
	d.numIndexes = RB_ShadowSides( shadowIndexes );
	if ( !d.numIndexes ) {
		return;
	}
	d.indexes = shadowIndexes;
	d.xyz = tess.xyz[0];
	d.xyzStride = sizeof( tess.xyz[0] );
	d.image[0] = tr.whiteImage;

	// the seam swaps the sides in a mirror
	d.cullType = CT_BACK_SIDED;
	d.stencil = RHI_STENCIL_INCR;
	rhi.Draw( &d );

	d.cullType = CT_FRONT_SIDED;
	d.stencil = RHI_STENCIL_DECR;
	rhi.Draw( &d );
}


/*
=================
RB_ShadowFinish

Darken everything that is is a shadow volume.
We have to delay this until everything has been shadowed,
because otherwise shadows from different body parts would
overlap and double darken.
=================
*/
void RB_ShadowFinish( void ) {
	if ( r_shadows->integer != 2 ) {
		return;
	}
	if ( glConfig.stencilBits < 4 ) {
		return;
	}

	static const glIndex_t	indexes[6] = { 0, 1, 2, 0, 2, 3 };
	static const vec4_t		xyz[4] = {
		{ -100, 100, -10 }, { 100, 100, -10 }, { 100, -100, -10 }, { -100, -100, -10 } };
	static const float		identity[16] = {
		1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1 };
	rhiDraw_t	d;

	rhi.SetClipPlane( NULL );
	rhi.SetModelView( identity );

	Com_Memset( &d, 0, sizeof( d ) );
	d.source = RHI_SRC_SHADOW;
	d.stencil = RHI_STENCIL_NONZERO;
	d.stateBits = GLS_DEPTHMASK_TRUE | GLS_SRCBLEND_DST_COLOR | GLS_DSTBLEND_ZERO;
	d.cullType = CT_TWO_SIDED;
	d.numVertexes = 4;
	d.numIndexes = 6;
	d.indexes = indexes;
	d.xyz = xyz[0];
	d.xyzStride = sizeof( xyz[0] );
	d.color[0] = d.color[1] = d.color[2] = 0.6f;
	d.color[3] = 1;
	d.image[0] = tr.whiteImage;
	rhi.Draw( &d );

	rhi.SetModelView( backEnd.viewParms.world.modelMatrix );
}


/*
=================
RB_ProjectionShadowDeform

=================
*/
void RB_ProjectionShadowDeform( void ) {
	float	*xyz;
	int		i;
	float	h;
	vec3_t	ground;
	vec3_t	light;
	float	groundDist;
	float	d;
	vec3_t	lightDir;

	xyz = ( float * ) tess.xyz;

	ground[0] = backEnd.or.axis[0][2];
	ground[1] = backEnd.or.axis[1][2];
	ground[2] = backEnd.or.axis[2][2];

	groundDist = backEnd.or.origin[2] - backEnd.currentEntity->e.shadowPlane;

	VectorCopy( backEnd.currentEntity->lightDir, lightDir );
	d = DotProduct( lightDir, ground );
	// don't let the shadows get too long or go negative
	if ( d < 0.5 ) {
		VectorMA( lightDir, (0.5 - d), ground, lightDir );
		d = DotProduct( lightDir, ground );
	}
	d = 1.0 / d;

	light[0] = lightDir[0] * d;
	light[1] = lightDir[1] * d;
	light[2] = lightDir[2] * d;

	for ( i = 0; i < tess.numVertexes; i++, xyz += 4 ) {
		h = DotProduct( xyz, ground ) + groundDist;

		xyz[0] -= light[0] * h;
		xyz[1] -= light[1] * h;
		xyz[2] -= light[2] * h;
	}
}
