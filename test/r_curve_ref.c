/*
 * Curved surfaces two ways, for src/render/curve_test.zig: the original
 * code/renderer/tr_curve.c (compiled with its functions renamed ref_*, see
 * build.zig) and the Zig port (src/render/curve.zig), over ri.Malloc/ri.Free stubs that check
 * every block's end and fill freed blocks as Z_Free does.
 */
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../code/renderer/tr_local.h"

srfGridMesh_t *ref_R_SubdividePatchToGrid( int width, int height, drawVert_t points[MAX_PATCH_SIZE*MAX_PATCH_SIZE] );
srfGridMesh_t *ref_R_GridInsertColumn( srfGridMesh_t *grid, int column, int row, vec3_t point, float loderror );
srfGridMesh_t *ref_R_GridInsertRow( srfGridMesh_t *grid, int row, int column, vec3_t point, float loderror );
void ref_R_FreeSurfaceGridMesh( srfGridMesh_t *grid );

trGlobals_t tr;
glconfig_t glConfig;
refimport_t ri;

static cvar_t cv_subdivisions;
cvar_t *r_subdivisions = &cv_subdivisions;
static cvar_t cv_detail;
cvar_t *r_curveDetail = &cv_detail;
void c_detail( float detail ) { cv_detail.value = detail; }

void QDECL Com_Error( int level, const char *fmt, ... ) {
	(void)level; (void)fmt;
	abort();
}

void QDECL Com_Printf( const char *fmt, ... ) {
	(void)fmt;
}

/* Each block: its size, then the bytes, then 16 guard bytes. */
#define GUARD 16
static int blocks_out, guards_broken;

static void *stub_Malloc( int bytes ) {
	int *p = malloc( sizeof( int ) * 4 + bytes + GUARD );
	p[0] = bytes;
	memset( (byte *)( p + 4 ) + bytes, 0x5c, GUARD );
	memset( p + 4, 0xcd, bytes );
	blocks_out++;
	return p + 4;
}

static void stub_Free( void *ptr ) {
	int *p = (int *)ptr - 4;
	int k;
	for ( k = 0; k < GUARD; k++ ) {
		if ( ( (byte *)ptr )[p[0] + k] != 0x5c ) {
			guards_broken++;
		}
	}
	memset( ptr, 0xaa, p[0] );
	blocks_out--;
	free( p );
}

static void __attribute__((noinline)) poison_stack( void ) {
	volatile byte junk[300000];
	int k;
	for ( k = 0; k < (int)sizeof junk; k++ ) {
		junk[k] = (byte)( 0x5a ^ k );
	}
}

void c_setup( float subdivisions ) {
	ri.Malloc = stub_Malloc;
	ri.Free = stub_Free;
	cv_subdivisions.value = subdivisions;
}

int c_blocks_out( void ) {
	return blocks_out;
}

int c_guards_broken( void ) {
	return guards_broken;
}

/* Copies the points (the C may write its argument? it does not, but each
   side gets its own) and subdivides on either side. */
srfGridMesh_t *c_subdivide( int ref, int width, int height, const drawVert_t *points ) {
	static drawVert_t copy[MAX_PATCH_SIZE * MAX_PATCH_SIZE];
	memcpy( copy, points, sizeof( drawVert_t ) * width * height );
	poison_stack();
	return ref ? ref_R_SubdividePatchToGrid( width, height, copy ) : R_SubdividePatchToGrid( width, height, copy );
}

srfGridMesh_t *c_insert( int ref, int column_not_row, srfGridMesh_t *grid, int at, int across, const float *point, float loderror ) {
	vec3_t p;
	VectorCopy( point, p );
	poison_stack();
	if ( column_not_row ) {
		return ref ? ref_R_GridInsertColumn( grid, at, across, p, loderror ) : R_GridInsertColumn( grid, at, across, p, loderror );
	}
	return ref ? ref_R_GridInsertRow( grid, at, across, p, loderror ) : R_GridInsertRow( grid, at, across, p, loderror );
}

void c_free( int ref, srfGridMesh_t *grid ) {
	if ( ref ) {
		ref_R_FreeSurfaceGridMesh( grid );
	} else {
		R_FreeSurfaceGridMesh( grid );
	}
}

const int c_layout[] = {
	sizeof( drawVert_t ), sizeof( srfGridMesh_t ), offsetof( srfGridMesh_t, lodOrigin ), offsetof( srfGridMesh_t, lodFixed ),
	offsetof( srfGridMesh_t, width ), offsetof( srfGridMesh_t, widthLodError ), offsetof( srfGridMesh_t, verts ),
	MAX_PATCH_SIZE, MAX_GRID_SIZE, SF_GRID,
};

/* As c_insert, the point being vertex `vert` of the grid itself (as when a
   patch is stitched to itself): the grid is freed under it. */
srfGridMesh_t *c_insert_own( int ref, int column_not_row, srfGridMesh_t *grid, int at, int across, int vert, float loderror ) {
	float *p = grid->verts[vert].xyz;
	poison_stack();
	if ( column_not_row ) {
		return ref ? ref_R_GridInsertColumn( grid, at, across, p, loderror ) : R_GridInsertColumn( grid, at, across, p, loderror );
	}
	return ref ? ref_R_GridInsertRow( grid, at, across, p, loderror ) : R_GridInsertRow( grid, at, across, p, loderror );
}
