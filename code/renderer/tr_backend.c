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

backEndData_t	*backEndData[SMP_FRAMES];
backEndState_t	backEnd;




/*
================
RB_Hyperspace

A player has predicted a teleport, but hasn't arrived yet
================
*/
static void RB_Hyperspace( void ) {
	float		c;

	if ( !backEnd.isHyperspace ) {
		// do initialization shit
	}

	float	color[4];

	c = ( backEnd.refdef.time & 255 ) / 255.0f;
	color[0] = color[1] = color[2] = c;
	color[3] = 1;
	rhi.Clear( GL_COLOR_BUFFER_BIT, color );

	backEnd.isHyperspace = qtrue;
}


static void SetViewportAndScissor( void ) {
	rhi.SetProjection( backEnd.viewParms.projectionMatrix );

	// set the window clipping
	rhi.SetViewport( backEnd.viewParms.viewportX, backEnd.viewParms.viewportY, 
		backEnd.viewParms.viewportWidth, backEnd.viewParms.viewportHeight );
}

/*
=================
RB_FinishView

r_edgeAA, r_sharpen, r_bloom and r_sunShafts: smooths the edges of the last view
of the world, sharpens it, lets it glow and adds the sun's light, before what is
drawn above it
=================
*/
static qboolean	unfinished;
static int		unfinishedView[4];
static qboolean	unfinishedHasSun;
static float	unfinishedSun[3];		// right, up, ahead
static float	unfinishedSlope[2];
static qboolean	unfinishedHasCamera;	// a view of the world as it is
static gpuCamera_t	unfinishedCamera;

static void RB_FinishView( void ) {
	if ( !unfinished ) {
		return;
	}
	unfinished = qfalse;
	if ( r_edgeAA->integer ) {
		rhi.Smooth( r_edgeAA->integer, unfinishedView[0], unfinishedView[1], unfinishedView[2], unfinishedView[3] );
	}
	if ( r_sharpen->value > 0 ) {
		rhi.Sharpen( unfinishedView[0], unfinishedView[1], unfinishedView[2], unfinishedView[3], r_sharpen->value );
	}
	if ( r_bloom->value > 0 ) {
		rhi.Bloom( unfinishedView[0], unfinishedView[1], unfinishedView[2], unfinishedView[3], r_bloom->value, r_bloomThreshold->value );
	}
	if ( r_sunShafts->value > 0 && unfinishedHasCamera ) {
		rhi.Shafts( unfinishedView[0], unfinishedView[1], unfinishedView[2], unfinishedView[3], unfinishedHasSun ? unfinishedSun : NULL, unfinishedSlope, &unfinishedCamera, r_sunShafts->value );
	}
}

/*
=================
RB_FindSun

For r_sunShafts: the view that was just drawn, and where the sun is in it, if
the sky's picture has one, some sky was drawn, and it isn't behind the viewer
=================
*/
static void RB_FindSun( void ) {
	const orientationr_t	*o = &backEnd.viewParms.or;
	float					ahead;

	if ( !unfinished ) {
		return;
	}
	unfinishedSlope[0] = 1 / backEnd.viewParms.projectionMatrix[0];
	unfinishedSlope[1] = 1 / backEnd.viewParms.projectionMatrix[5];
	unfinishedHasCamera = qtrue;
	Com_Memcpy( unfinishedCamera.axis, o->axis, sizeof( unfinishedCamera.axis ) );
	VectorCopy( o->origin, unfinishedCamera.origin );
	unfinishedCamera.time = backEnd.refdef.time;
	if ( !backEnd.skyRenderedThisView || ( tr.sunSeen[0] == 0 && tr.sunSeen[1] == 0 && tr.sunSeen[2] == 0 ) ) {
		return;
	}
	ahead = DotProduct( tr.sunSeen, o->axis[0] );
	if ( !( ahead > 0.05f ) ) {
		return;
	}
	unfinishedHasSun = qtrue;
	unfinishedSun[0] = -DotProduct( tr.sunSeen, o->axis[1] );
	unfinishedSun[1] = DotProduct( tr.sunSeen, o->axis[2] );
	unfinishedSun[2] = ahead;
}

/*
=================
RB_BeginDrawingView

Any mirrored or portaled views have already been drawn, so prepare
to actually render the visible surfaces for this view
=================
*/
void RB_BeginDrawingView (void) {
	int clearBits = 0;
	float	clearColor[4] = { 0, 0, 0, 1 };

	// we will need to change the projection matrix before drawing
	// 2D images again
	backEnd.projection2D = qfalse;

	if ( backEnd.refdef.rdflags & RDF_NOWORLDMODEL ) {
		RB_FinishView();	// this one clears the depth of its part
	} else {
		unfinished = qtrue;
		unfinishedHasSun = qfalse;
		unfinishedHasCamera = qfalse;
		unfinishedView[0] = backEnd.viewParms.viewportX;
		unfinishedView[1] = backEnd.viewParms.viewportY;
		unfinishedView[2] = backEnd.viewParms.viewportWidth;
		unfinishedView[3] = backEnd.viewParms.viewportHeight;
	}

	//
	// set the modelview matrix for the viewer
	//
	SetViewportAndScissor();

	// clear relevant buffers
	clearBits = GL_DEPTH_BUFFER_BIT;

	if ( r_shadows->integer == 2 )
	{
		clearBits |= GL_STENCIL_BUFFER_BIT;
	}
	if ( r_fastsky->integer && !( backEnd.refdef.rdflags & RDF_NOWORLDMODEL ) )
	{
		clearBits |= GL_COLOR_BUFFER_BIT;	// FIXME: only if sky shaders have been used
#ifdef _DEBUG
		clearColor[0] = 0.8f; clearColor[1] = 0.7f; clearColor[2] = 0.4f;	// FIXME: get color of sky
#endif
	}
	rhi.Clear( clearBits, clearColor );

	if ( ( backEnd.refdef.rdflags & RDF_HYPERSPACE ) )
	{
		RB_Hyperspace();
		return;
	}
	else
	{
		backEnd.isHyperspace = qfalse;
	}

	// we will only draw a sun if there was sky rendered in this view
	backEnd.skyRenderedThisView = qfalse;

	// clip to the plane of the portal
	if ( backEnd.viewParms.isPortal ) {
		float	plane[4];
		double	plane2[4];

		plane[0] = backEnd.viewParms.portalPlane.normal[0];
		plane[1] = backEnd.viewParms.portalPlane.normal[1];
		plane[2] = backEnd.viewParms.portalPlane.normal[2];
		plane[3] = backEnd.viewParms.portalPlane.dist;

		plane2[0] = DotProduct (backEnd.viewParms.or.axis[0], plane);
		plane2[1] = DotProduct (backEnd.viewParms.or.axis[1], plane);
		plane2[2] = DotProduct (backEnd.viewParms.or.axis[2], plane);
		plane2[3] = DotProduct (plane, backEnd.viewParms.or.origin) - plane[3];

		rhi.SetClipPlane( plane2 );
	} else {
		rhi.SetClipPlane( NULL );
	}
}


#define	MAC_EVENT_PUMP_MSEC		5

/*
==================
RB_OccludeView

r_ssao: less light where the opaque surfaces of the view meet.  soft: for
r_softSmoke, how far they are is needed for what is drawn next.  shines: for
r_shine, what shiny ones reflect
==================
*/
static void RB_OccludeView( qboolean dark, qboolean soft, qboolean shines ) {
	rhi.Occlude( backEnd.viewParms.viewportX, backEnd.viewParms.viewportY,
		backEnd.viewParms.viewportWidth, backEnd.viewParms.viewportHeight, dark ? r_ssao->value : 0, r_ssaoRadius->value, soft, shines ? r_shine->value : 0 );
}

/*
==================
RB_HasSoft

Whether the view may have something that r_softSmoke makes fade
==================
*/
static qboolean RB_HasSoft( void ) {
	int		i;

	if ( !( r_softSmoke->value > 0 ) ) {
		return qfalse;
	}
	for ( i = 0 ; i < backEnd.refdef.num_entities ; i++ ) {
		if ( R_IS_SOFT( &backEnd.refdef.entities[i].e ) ) {
			return qtrue;
		}
	}
	return qfalse;
}

/*
==================
RB_GunScale

r_gunScale: how large the player's weapon is in this view
==================
*/
static float RB_GunScale( void ) {
	if ( backEnd.refdef.rdflags & RDF_NOWORLDMODEL ) {
		return 1;
	}
	if ( !( r_gunScale->value >= GUN_SCALE_MIN ) ) {
		return GUN_SCALE_MIN;
	}
	return r_gunScale->value < 1 ? r_gunScale->value : 1;
}

/*
==================
RB_SetClose

The depth range prevents the view model from poking into walls.  Its picture
shrinks towards the middle of the view's lower edge.
==================
*/
static void RB_SetClose( qboolean close, float scale ) {
	float	m[16];
	int		i;

	rhi.SetDepthRange( 0, close ? 0.3f : 1 );
	if ( scale == 1 ) {
		return;
	}
	Com_Memcpy( m, backEnd.viewParms.projectionMatrix, sizeof( m ) );
	if ( close ) {
		for ( i = 0 ; i < 16 ; i += 4 ) {
			m[i] = m[i] * scale;
			m[i + 1] = m[i + 1] * scale - m[i + 3] * ( 1 - scale );
		}
	}
	rhi.SetProjection( m );
}

/*
==================
RB_RenderDrawSurfList
==================
*/
void RB_RenderDrawSurfList( drawSurf_t *drawSurfs, int numDrawSurfs ) {
	shader_t		*shader, *oldShader;
	int				fogNum, oldFogNum;
	int				entityNum, oldEntityNum;
	int				dlighted, oldDlighted;
	qboolean		depthRange, oldDepthRange;
	qboolean		occlude, dark, soft, shadows, shines;
	float			scale;
	int				i;
	drawSurf_t		*drawSurf;
	int				oldSort;
	float			originalTime;

	// save original time for entity shader offsets
	originalTime = backEnd.refdef.floatTime;

	// clear the z buffer, set the modelview, etc
	RB_BeginDrawingView ();

	// darkened between the opaque surfaces and smoke, glass and the like
	occlude = !( backEnd.refdef.rdflags & ( RDF_NOWORLDMODEL | RDF_HYPERSPACE ) );
	dark = occlude && r_ssao->value > 0;
	soft = occlude && RB_HasSoft();
	shadows = occlude && r_playerShadows->value > 0 && !backEnd.viewParms.isPortal;
	shines = occlude && r_shine->value > 0 && !backEnd.viewParms.isPortal;
	occlude = dark || soft || shadows || shines;

	// draw everything
	oldEntityNum = -1;
	backEnd.currentEntity = &tr.worldEntity;
	oldShader = NULL;
	oldFogNum = -1;
	oldDepthRange = qfalse;
	oldDlighted = qfalse;
	oldSort = -1;
	depthRange = qfalse;
	scale = RB_GunScale();

	backEnd.pc.c_surfaces += numDrawSurfs;

	for (i = 0, drawSurf = drawSurfs ; i < numDrawSurfs ; i++, drawSurf++) {
		if ( drawSurf->sort == oldSort ) {
			// fast path, same as previous sort
			rb_surfaceTable[ *drawSurf->surface ]( drawSurf->surface );
			continue;
		}
		oldSort = drawSurf->sort;
		R_DecomposeSort( drawSurf->sort, &entityNum, &shader, &fogNum, &dlighted );

		//
		// change the tess parameters if needed
		// a "entityMergable" shader is a shader that can have surfaces from seperate
		// entities merged into a single batch, like smoke and blood puff sprites
		if (shader != oldShader || fogNum != oldFogNum || dlighted != oldDlighted 
			|| ( entityNum != oldEntityNum && !shader->entityMergable ) ) {
			if (oldShader != NULL) {
				RB_EndSurface();
			}
			if ( occlude && shader->sort > SS_SEE_THROUGH ) {
				occlude = qfalse;
				if ( shadows ) {
					RB_PlayerShadows();
				}
				RB_OccludeView( dark, soft, shines );
			}
			RB_BeginSurface( shader, fogNum );
			oldShader = shader;
			oldFogNum = fogNum;
			oldDlighted = dlighted;
		}

		//
		// change the modelview matrix if needed
		//
		if ( entityNum != oldEntityNum ) {
			// hack the depth range to prevent view model from poking into walls
			depthRange = entityNum != ENTITYNUM_WORLD && ( backEnd.refdef.entities[entityNum].e.renderfx & RF_DEPTHHACK );
			// smoke of the weapon's isn't as large as other smoke in its batch
			if ( depthRange != oldDepthRange && scale != 1 && tess.numIndexes ) {
				RB_EndSurface();
				RB_BeginSurface( shader, fogNum );
			}

			if ( entityNum != ENTITYNUM_WORLD ) {
				backEnd.currentEntity = &backEnd.refdef.entities[entityNum];
				backEnd.refdef.floatTime = originalTime - backEnd.currentEntity->e.shaderTime;
				// we have to reset the shaderTime as well otherwise image animations start
				// from the wrong frame
				tess.shaderTime = backEnd.refdef.floatTime - tess.shader->timeOffset;

				// set up the transformation matrix
				R_RotateForEntity( backEnd.currentEntity, &backEnd.viewParms, &backEnd.or );

				// set up the dynamic lighting if needed
				if ( backEnd.currentEntity->needDlights ) {
					R_TransformDlights( backEnd.refdef.num_dlights, backEnd.refdef.dlights, &backEnd.or );
				}
			} else {
				backEnd.currentEntity = &tr.worldEntity;
				backEnd.refdef.floatTime = originalTime;
				backEnd.or = backEnd.viewParms.world;
				// we have to reset the shaderTime as well otherwise image animations on
				// the world (like water) continue with the wrong frame
				tess.shaderTime = backEnd.refdef.floatTime - tess.shader->timeOffset;
				R_TransformDlights( backEnd.refdef.num_dlights, backEnd.refdef.dlights, &backEnd.or );
			}

			rhi.SetModelView( backEnd.or.modelMatrix );

			//
			// change depthrange if needed
			//
			if ( oldDepthRange != depthRange ) {
				RB_SetClose( depthRange, scale );
				oldDepthRange = depthRange;
			}

			oldEntityNum = entityNum;
		}

		// add the triangles for this surface
		rb_surfaceTable[ *drawSurf->surface ]( drawSurf->surface );
	}

	backEnd.refdef.floatTime = originalTime;

	// draw the contents of the last shader batch
	if (oldShader != NULL) {
		RB_EndSurface();
	}
	if ( occlude && ( dark || shadows || shines ) ) {
		if ( shadows ) {
			RB_PlayerShadows();
		}
		RB_OccludeView( dark, qfalse, shines );
	}

	// go back to the world modelview matrix
	rhi.SetModelView( backEnd.viewParms.world.modelMatrix );
	if ( depthRange ) {
		RB_SetClose( qfalse, scale );
	}

	if ( !( backEnd.refdef.rdflags & ( RDF_NOWORLDMODEL | RDF_HYPERSPACE ) ) ) {
		RB_FindSun();
	}

#if 0
	RB_DrawSun();
#endif
	// darken down any stencil shadows
	RB_ShadowFinish();		

	// add light flares on lights that aren't obscured
	RB_RenderFlares();
}


/*
============================================================================

RENDER BACK END THREAD FUNCTIONS

============================================================================
*/

/*
================
RB_SetGL2D

================
*/
void	RB_SetGL2D (void) {
	RB_FinishView();

	backEnd.projection2D = qtrue;

	// set 2D virtual screen size
	float	ortho[16], identity[16];

	backEnd.projection2D = qtrue;

	// set 2D virtual screen size
	rhi.SetViewport( 0, 0, glConfig.vidWidth, glConfig.vidHeight );
	// glOrtho( 0, vidWidth, vidHeight, 0, 0, 1 )
	Com_Memset( ortho, 0, sizeof( ortho ) );
	ortho[0] = 2.0f / glConfig.vidWidth;
	ortho[5] = -2.0f / glConfig.vidHeight;
	ortho[10] = -2.0f;
	ortho[12] = -1.0f;
	ortho[13] = 1.0f;
	ortho[14] = -1.0f;
	ortho[15] = 1.0f;
	rhi.SetProjection( ortho );
	Com_Memset( identity, 0, sizeof( identity ) );
	identity[0] = identity[5] = identity[10] = identity[15] = 1.0f;
	rhi.SetModelView( identity );

	rhi.SetClipPlane( NULL );

	// set time for 2D shaders
	backEnd.refdef.time = ri.Milliseconds();
	backEnd.refdef.floatTime = backEnd.refdef.time * 0.001f;
}


/*
=============
R_UploadScratchImage

Cinematic frame upload
=============
*/
static void R_UploadScratchImage( image_t *image, int cols, int rows, const byte *data, qboolean dirty ) {
	// if the scratchImage isn't in the format we want, specify it as a new texture
	if ( cols != image->width || rows != image->height ) {
		image->width = image->uploadWidth = cols;
		image->height = image->uploadHeight = rows;
		rhi.ImageLevel( image, 0, GL_RGB8, cols, rows, data );
		rhi.ImageFilter( image, GL_LINEAR, GL_LINEAR, 0 );
		rhi.ImageWrap( image, GL_CLAMP );
	} else {
		if (dirty) {
			// otherwise, just subimage upload it so that drivers can tell we are going to be changing
			// it and don't try and do a texture compression
			rhi.ImageSubLevel( image, cols, rows, data );
		}
	}
}

/*
=============
RE_StretchRaw

FIXME: not exactly backend
Stretches a raw 32 bit power of 2 bitmap image over the given screen rectangle.
Used for cinematics.
=============
*/
void RE_StretchRaw (int x, int y, int w, int h, int cols, int rows, const byte *data, int client, qboolean dirty) {
	int			start, end;

	if ( !tr.registered ) {
		return;
	}
	R_SyncRenderThread();

	// the 2D pictures before it are under it
	if ( tess.numIndexes ) {
		RB_EndSurface();
	}

	start = end = 0;
	if ( r_speeds->integer ) {
		start = ri.Milliseconds();
	}

	// make sure rows and cols are powers of 2
	if ( cols <= 0 || ( cols & ( cols - 1 ) ) || rows <= 0 || ( rows & ( rows - 1 ) ) ) {
		ri.Error (ERR_DROP, "Draw_StretchRaw: size not a power of 2: %i by %i", cols, rows);
	}

	R_UploadScratchImage( tr.scratchImage[client], cols, rows, data, dirty );

	if ( r_speeds->integer ) {
		end = ri.Milliseconds();
		ri.Printf( PRINT_ALL, "cinematic upload %i, %i: %i msec\n", cols, rows, end - start );
	}

	RB_SetGL2D();

	{
		static const glIndex_t	indexes[6] = { 0, 1, 2, 0, 2, 3 };
		vec4_t		xyz[4] = { { x, y, 0, 0 }, { x+w, y, 0, 0 }, { x+w, y+h, 0, 0 }, { x, y+h, 0, 0 } };
		vec2_t		st[4] = {
			{ 0.5f / cols, 0.5f / rows }, { ( cols - 0.5f ) / cols, 0.5f / rows },
			{ ( cols - 0.5f ) / cols, ( rows - 0.5f ) / rows }, { 0.5f / cols, ( rows - 0.5f ) / rows } };
		rhiDraw_t	d;

		Com_Memset( &d, 0, sizeof( d ) );
		d.source = RHI_SRC_MISC;
		d.stateBits = GLS_DEPTHTEST_DISABLE | GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
		d.cullType = CT_TWO_SIDED;
		d.numVertexes = 4;
		d.numIndexes = 6;
		d.indexes = indexes;
		d.xyz = xyz[0];
		d.xyzStride = sizeof( xyz[0] );
		d.color[0] = d.color[1] = d.color[2] = tr.identityLight;
		d.color[3] = 1;
		d.image[0] = tr.scratchImage[client];
		d.st[0] = st[0];
		d.stStride[0] = sizeof( st[0] );
		rhi.Draw( &d );
	}
}

void RE_UploadCinematic (int w, int h, int cols, int rows, const byte *data, int client, qboolean dirty) {

	R_UploadScratchImage( tr.scratchImage[client], cols, rows, data, dirty );
}


/*
=============
RB_SetColor

=============
*/
const void	*RB_SetColor( const void *data ) {
	const setColorCommand_t	*cmd;

	cmd = (const setColorCommand_t *)data;

	// (by way of int: what doesn't fit in a byte has no meaning in C)
	backEnd.color2D[0] = (int)( cmd->color[0] * 255 );
	backEnd.color2D[1] = (int)( cmd->color[1] * 255 );
	backEnd.color2D[2] = (int)( cmd->color[2] * 255 );
	backEnd.color2D[3] = (int)( cmd->color[3] * 255 );

	return (const void *)(cmd + 1);
}

/*
=============
RB_StretchPic
=============
*/
const void *RB_StretchPic ( const void *data ) {
	const stretchPicCommand_t	*cmd;
	shader_t *shader;
	int		numVerts, numIndexes;

	cmd = (const stretchPicCommand_t *)data;

	if ( !backEnd.projection2D ) {
		RB_SetGL2D();
	}

	shader = cmd->shader;
	// (an empty batch is the last one of a view: its fog, entity and time are
	// not this picture's)
	if ( shader != tess.shader || !tess.numIndexes ) {
		if ( tess.numIndexes ) {
			RB_EndSurface();
		}
		backEnd.currentEntity = &backEnd.entity2D;
		RB_BeginSurface( shader, 0 );
	}

	RB_CHECKOVERFLOW( 4, 6 );
	numVerts = tess.numVertexes;
	numIndexes = tess.numIndexes;

	tess.numVertexes += 4;
	tess.numIndexes += 6;

	tess.indexes[ numIndexes ] = numVerts + 3;
	tess.indexes[ numIndexes + 1 ] = numVerts + 0;
	tess.indexes[ numIndexes + 2 ] = numVerts + 2;
	tess.indexes[ numIndexes + 3 ] = numVerts + 2;
	tess.indexes[ numIndexes + 4 ] = numVerts + 0;
	tess.indexes[ numIndexes + 5 ] = numVerts + 1;

	*(int *)tess.vertexColors[ numVerts ] =
		*(int *)tess.vertexColors[ numVerts + 1 ] =
		*(int *)tess.vertexColors[ numVerts + 2 ] =
		*(int *)tess.vertexColors[ numVerts + 3 ] = *(int *)backEnd.color2D;

	tess.xyz[ numVerts ][0] = cmd->x;
	tess.xyz[ numVerts ][1] = cmd->y;
	tess.xyz[ numVerts ][2] = 0;

	tess.texCoords[ numVerts ][0][0] = cmd->s1;
	tess.texCoords[ numVerts ][0][1] = cmd->t1;

	tess.xyz[ numVerts + 1 ][0] = cmd->x + cmd->w;
	tess.xyz[ numVerts + 1 ][1] = cmd->y;
	tess.xyz[ numVerts + 1 ][2] = 0;

	tess.texCoords[ numVerts + 1 ][0][0] = cmd->s2;
	tess.texCoords[ numVerts + 1 ][0][1] = cmd->t1;

	tess.xyz[ numVerts + 2 ][0] = cmd->x + cmd->w;
	tess.xyz[ numVerts + 2 ][1] = cmd->y + cmd->h;
	tess.xyz[ numVerts + 2 ][2] = 0;

	tess.texCoords[ numVerts + 2 ][0][0] = cmd->s2;
	tess.texCoords[ numVerts + 2 ][0][1] = cmd->t2;

	tess.xyz[ numVerts + 3 ][0] = cmd->x;
	tess.xyz[ numVerts + 3 ][1] = cmd->y + cmd->h;
	tess.xyz[ numVerts + 3 ][2] = 0;

	tess.texCoords[ numVerts + 3 ][0][0] = cmd->s1;
	tess.texCoords[ numVerts + 3 ][0][1] = cmd->t2;

	return (const void *)(cmd + 1);
}


/*
=============
RB_DrawSurfs

=============
*/
const void	*RB_DrawSurfs( const void *data ) {
	const drawSurfsCommand_t	*cmd;

	// finish any 2D drawing if needed
	if ( tess.numIndexes ) {
		RB_EndSurface();
	}

	cmd = (const drawSurfsCommand_t *)data;

	backEnd.refdef = cmd->refdef;
	backEnd.viewParms = cmd->viewParms;

	RB_RenderDrawSurfList( cmd->drawSurfs, cmd->numDrawSurfs );

	return (const void *)(cmd + 1);
}


/*
=============
RB_DrawBuffer

=============
*/
const void	*RB_DrawBuffer( const void *data ) {
	const drawBufferCommand_t	*cmd;

	cmd = (const drawBufferCommand_t *)data;

	// clear screen for debugging
	if ( r_clear->integer ) {
		static const float clearColor[4] = { 1, 0, 0.5, 1 };
		rhi.Clear( GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT, clearColor );
	}

	return (const void *)(cmd + 1);
}

/*
===============
RB_DrawDebugLines

Two points for each line, in the space of the current modelview matrix.
===============
*/
void RB_DrawDebugLines( int numLines, const vec4_t *xyz, const float color[4], unsigned long stateBits ) {
	static glIndex_t	indexes[SHADER_MAX_VERTEXES*2];
	rhiDraw_t			d;
	int					i;

	if ( numLines > SHADER_MAX_VERTEXES ) {
		numLines = SHADER_MAX_VERTEXES;
	}
	for ( i = 0 ; i < numLines * 2 ; i++ ) {
		indexes[i] = i;
	}

	Com_Memset( &d, 0, sizeof( d ) );
	d.source = RHI_SRC_DEBUG;
	d.primitive = RHI_PRIM_LINES;
	d.stateBits = stateBits;
	d.cullType = CT_TWO_SIDED;
	d.numVertexes = numLines * 2;
	d.numIndexes = numLines * 2;
	d.indexes = indexes;
	d.xyz = xyz[0];
	d.xyzStride = sizeof( xyz[0] );
	Vector4Copy( color, d.color );
	d.image[0] = tr.whiteImage;
	rhi.Draw( &d );
}


/*
===============
RB_ShowImages

Draw all the images to the screen, on top of whatever
was there.
===============
*/
void RB_ShowImages( void ) {
	int		i;
	image_t	*image;
	float	x, y, w, h;
	static const float	black[4] = { 0, 0, 0, 1 };

	if ( !backEnd.projection2D ) {
		RB_SetGL2D();
	}

	rhi.Clear( GL_COLOR_BUFFER_BIT, black );

	for ( i=0 ; i<tr.numImages ; i++ ) {
		image = tr.images[i];

		w = glConfig.vidWidth / 20;
		h = glConfig.vidHeight / 15;
		x = i % 20 * w;
		y = i / 20 * h;

		// show in proportional size in mode 2
		if ( r_showImages->integer == 2 ) {
			w *= image->uploadWidth / 512.0f;
			h *= image->uploadHeight / 512.0f;
		}

		static const glIndex_t	indexes[6] = { 0, 1, 2, 0, 2, 3 };
		static const vec2_t		st[4] = { { 0, 0 }, { 1, 0 }, { 1, 1 }, { 0, 1 } };
		vec4_t		xyz[4] = { { x, y }, { x + w, y }, { x + w, y + h }, { x, y + h } };
		rhiDraw_t	d;

		Com_Memset( &d, 0, sizeof( d ) );
		d.source = RHI_SRC_DEBUG;
		d.stateBits = GLS_DEPTHTEST_DISABLE | GLS_SRCBLEND_SRC_ALPHA | GLS_DSTBLEND_ONE_MINUS_SRC_ALPHA;
		d.cullType = CT_TWO_SIDED;
		d.numVertexes = 4;
		d.numIndexes = 6;
		d.indexes = indexes;
		d.xyz = xyz[0];
		d.xyzStride = sizeof( xyz[0] );
		d.color[0] = d.color[1] = d.color[2] = d.color[3] = 1;
		d.image[0] = image;
		d.st[0] = st[0];
		d.stStride[0] = sizeof( st[0] );
		rhi.Draw( &d );
	}

}


/*
=============
RB_SwapBuffers

=============
*/
const void	*RB_SwapBuffers( const void *data ) {
	const swapBuffersCommand_t	*cmd;

	// finish any 2D drawing if needed
	if ( tess.numIndexes ) {
		RB_EndSurface();
	}

	RB_FinishView();

	// texture swapping test
	if ( r_showImages->integer ) {
		RB_ShowImages();
	}

	cmd = (const swapBuffersCommand_t *)data;

	GLimp_EndFrame();

	backEnd.projection2D = qfalse;

	return (const void *)(cmd + 1);
}

/*
====================
RB_ExecuteRenderCommands

This function will be called synchronously if running without
smp extensions, or asynchronously by another thread.
====================
*/
void RB_ExecuteRenderCommands( const void *data ) {
	int		t1, t2;

	t1 = ri.Milliseconds ();

	if ( !r_smp->integer || data == backEndData[0]->commands.cmds ) {
		backEnd.smpFrame = 0;
	} else {
		backEnd.smpFrame = 1;
	}

	while ( 1 ) {
		switch ( *(const int *)data ) {
		case RC_SET_COLOR:
			data = RB_SetColor( data );
			break;
		case RC_STRETCH_PIC:
			data = RB_StretchPic( data );
			break;
		case RC_DRAW_SURFS:
			data = RB_DrawSurfs( data );
			break;
		case RC_DRAW_BUFFER:
			data = RB_DrawBuffer( data );
			break;
		case RC_SWAP_BUFFERS:
			data = RB_SwapBuffers( data );
			break;
		case RC_SCREENSHOT:
			RB_FinishView();
			data = RB_TakeScreenshotCmd( data );
			break;
		case RC_VIDEOFRAME:
			RB_FinishView();
			data = RB_TakeVideoFrameCmd( data );
			break;

		case RC_END_OF_LIST:
		default:
			// stop rendering on this thread
			t2 = ri.Milliseconds ();
			backEnd.pc.msec = t2 - t1;
			return;
		}
	}

}


/*
================
RB_RenderThread
================
*/
void RB_RenderThread( void ) {
	const void	*data;

	// wait for either a rendering command or a quit command
	while ( 1 ) {
		// sleep until we have work to do
		data = GLimp_RendererSleep();

		if ( !data ) {
			return;	// all done, renderer is shutting down
		}

		renderThreadActive = qtrue;

		RB_ExecuteRenderCommands( data );

		renderThreadActive = qfalse;
	}
}

