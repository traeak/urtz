/* Reference for the collision map test (src/cm/load_test.zig): the
   original code/qcommon/cm_load.c, with the cm_test.c, cm_trace.c,
   cm_patch.c and cm_polylib.c that read what it builds, every global
   renamed ref_*, so that they link beside the Zig side (src/cm/load.zig,
   query.zig, boxtrace.zig and patchcollide.zig).

   Both sides share the engine stand-ins below: a bump-allocated hunk,
   FS_ReadFile from memory, Com_Error longjmping back to cm_try_load.
   cm_compare_traces runs the same random traces, point and leaf queries
   through both. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define AddWindingToConvexHull ref_AddWindingToConvexHull
#define AllocWinding ref_AllocWinding
#define BaseWindingForPlane ref_BaseWindingForPlane
#define CM_AddFacetBevels ref_CM_AddFacetBevels
#define CM_AdjustAreaPortalState ref_CM_AdjustAreaPortalState
#define CM_AreasConnected ref_CM_AreasConnected
#define CM_BoundBrush ref_CM_BoundBrush
#define CM_BoundsIntersect ref_CM_BoundsIntersect
#define CM_BoundsIntersectPoint ref_CM_BoundsIntersectPoint
#define CM_BoxBrushes ref_CM_BoxBrushes
#define CM_BoxLeafnums ref_CM_BoxLeafnums
#define CM_BoxLeafnums_r ref_CM_BoxLeafnums_r
#define CM_BoxTrace ref_CM_BoxTrace
#define CM_CheckFacetPlane ref_CM_CheckFacetPlane
#define CM_Checksum ref_CM_Checksum
#define CM_ClearLevelPatches ref_CM_ClearLevelPatches
#define CM_ClearMap ref_CM_ClearMap
#define CM_ClipHandleToModel ref_CM_ClipHandleToModel
#define CM_ClusterPVS ref_CM_ClusterPVS
#define CM_DistanceFromLineSquared ref_CM_DistanceFromLineSquared
#define CM_DrawDebugSurface ref_CM_DrawDebugSurface
#define CM_EntityString ref_CM_EntityString
#define CM_FindPlane2 ref_CM_FindPlane2
#define CM_FloodAreaConnections ref_CM_FloodAreaConnections
#define CM_FloodArea_r ref_CM_FloodArea_r
#define CM_GeneratePatchCollide ref_CM_GeneratePatchCollide
#define CM_InitBoxHull ref_CM_InitBoxHull
#define CM_InlineModel ref_CM_InlineModel
#define CM_LeafArea ref_CM_LeafArea
#define CM_LeafCluster ref_CM_LeafCluster
#define CM_LoadMap ref_CM_LoadMap
#define CM_LumpChecksum ref_CM_LumpChecksum
#define CM_ModelBounds ref_CM_ModelBounds
#define CM_NumClusters ref_CM_NumClusters
#define CM_NumInlineModels ref_CM_NumInlineModels
#define CM_PlaneEqual ref_CM_PlaneEqual
#define CM_PointContents ref_CM_PointContents
#define CM_PointLeafnum ref_CM_PointLeafnum
#define CM_PointLeafnum_r ref_CM_PointLeafnum_r
#define CM_PositionTest ref_CM_PositionTest
#define CM_PositionTestInPatchCollide ref_CM_PositionTestInPatchCollide
#define CM_ProjectPointOntoVector ref_CM_ProjectPointOntoVector
#define CM_SnapVector ref_CM_SnapVector
#define CM_StoreBrushes ref_CM_StoreBrushes
#define CM_StoreLeafs ref_CM_StoreLeafs
#define CM_TempBoxModel ref_CM_TempBoxModel
#define CM_TestBoundingBoxInCapsule ref_CM_TestBoundingBoxInCapsule
#define CM_TestBoxInBrush ref_CM_TestBoxInBrush
#define CM_TestCapsuleInCapsule ref_CM_TestCapsuleInCapsule
#define CM_TestInLeaf ref_CM_TestInLeaf
#define CM_Trace ref_CM_Trace
#define CM_TraceBoundingBoxThroughCapsule ref_CM_TraceBoundingBoxThroughCapsule
#define CM_TraceCapsuleThroughCapsule ref_CM_TraceCapsuleThroughCapsule
#define CM_TracePointThroughPatchCollide ref_CM_TracePointThroughPatchCollide
#define CM_TraceThroughBrush ref_CM_TraceThroughBrush
#define CM_TraceThroughLeaf ref_CM_TraceThroughLeaf
#define CM_TraceThroughPatch ref_CM_TraceThroughPatch
#define CM_TraceThroughPatchCollide ref_CM_TraceThroughPatchCollide
#define CM_TraceThroughSphere ref_CM_TraceThroughSphere
#define CM_TraceThroughTree ref_CM_TraceThroughTree
#define CM_TraceThroughVerticalCylinder ref_CM_TraceThroughVerticalCylinder
#define CM_TransformedBoxTrace ref_CM_TransformedBoxTrace
#define CM_TransformedPointContents ref_CM_TransformedPointContents
#define CM_VectorDistanceSquared ref_CM_VectorDistanceSquared
#define CM_WriteAreaBits ref_CM_WriteAreaBits
#define CMod_LoadBrushSides ref_CMod_LoadBrushSides
#define CMod_LoadBrushes ref_CMod_LoadBrushes
#define CMod_LoadEntityString ref_CMod_LoadEntityString
#define CMod_LoadLeafBrushes ref_CMod_LoadLeafBrushes
#define CMod_LoadLeafSurfaces ref_CMod_LoadLeafSurfaces
#define CMod_LoadLeafs ref_CMod_LoadLeafs
#define CMod_LoadNodes ref_CMod_LoadNodes
#define CMod_LoadPatches ref_CMod_LoadPatches
#define CMod_LoadPlanes ref_CMod_LoadPlanes
#define CMod_LoadShaders ref_CMod_LoadShaders
#define CMod_LoadSubmodels ref_CMod_LoadSubmodels
#define CMod_LoadVisibility ref_CMod_LoadVisibility
#define CheckWinding ref_CheckWinding
#define ChopWinding ref_ChopWinding
#define ChopWindingInPlace ref_ChopWindingInPlace
#define ClipWindingEpsilon ref_ClipWindingEpsilon
#define CopyWinding ref_CopyWinding
#define CreateRotationMatrix ref_CreateRotationMatrix
#define FreeWinding ref_FreeWinding
#define RemoveColinearPoints ref_RemoveColinearPoints
#define ReverseWinding ref_ReverseWinding
#define RotatePoint ref_RotatePoint
#define SquareRootFloat ref_SquareRootFloat
#define TransposeMatrix ref_TransposeMatrix
#define WindingArea ref_WindingArea
#define WindingBounds ref_WindingBounds
#define WindingCenter ref_WindingCenter
#define WindingOnPlaneSide ref_WindingOnPlaneSide
#define WindingPlane ref_WindingPlane
#define box_brush ref_box_brush
#define box_model ref_box_model
#define box_planes ref_box_planes
#define c_active_windings ref_c_active_windings
#define c_brush_traces ref_c_brush_traces
#define c_patch_traces ref_c_patch_traces
#define c_peak_windings ref_c_peak_windings
#define c_pointcontents ref_c_pointcontents
#define c_removed ref_c_removed
#define c_totalPatchBlocks ref_c_totalPatchBlocks
#define c_totalPatchEdges ref_c_totalPatchEdges
#define c_totalPatchSurfaces ref_c_totalPatchSurfaces
#define c_traces ref_c_traces
#define c_winding_allocs ref_c_winding_allocs
#define c_winding_points ref_c_winding_points
#define cm ref_cm
#define cm_noAreas ref_cm_noAreas
#define cm_noCurves ref_cm_noCurves
#define cm_playerCurveClip ref_cm_playerCurveClip
#define cmod_base ref_cmod_base
#define pw ref_pw

#include "../code/qcommon/cm_load.c"
#include "../code/qcommon/cm_test.c"
#include "../code/qcommon/cm_trace.c"
#include "../code/qcommon/cm_patch.c"
#include "../code/qcommon/cm_polylib.c"

#undef AddWindingToConvexHull
#undef AllocWinding
#undef BaseWindingForPlane
#undef CM_AddFacetBevels
#undef CM_AdjustAreaPortalState
#undef CM_AreasConnected
#undef CM_BoundBrush
#undef CM_BoundsIntersect
#undef CM_BoundsIntersectPoint
#undef CM_BoxBrushes
#undef CM_BoxLeafnums
#undef CM_BoxLeafnums_r
#undef CM_BoxTrace
#undef CM_CheckFacetPlane
#undef CM_Checksum
#undef CM_ClearLevelPatches
#undef CM_ClearMap
#undef CM_ClipHandleToModel
#undef CM_ClusterPVS
#undef CM_DistanceFromLineSquared
#undef CM_DrawDebugSurface
#undef CM_EntityString
#undef CM_FindPlane2
#undef CM_FloodAreaConnections
#undef CM_FloodArea_r
#undef CM_GeneratePatchCollide
#undef CM_InitBoxHull
#undef CM_InlineModel
#undef CM_LeafArea
#undef CM_LeafCluster
#undef CM_LoadMap
#undef CM_LumpChecksum
#undef CM_ModelBounds
#undef CM_NumClusters
#undef CM_NumInlineModels
#undef CM_PlaneEqual
#undef CM_PointContents
#undef CM_PointLeafnum
#undef CM_PointLeafnum_r
#undef CM_PositionTest
#undef CM_PositionTestInPatchCollide
#undef CM_ProjectPointOntoVector
#undef CM_SnapVector
#undef CM_StoreBrushes
#undef CM_StoreLeafs
#undef CM_TempBoxModel
#undef CM_TestBoundingBoxInCapsule
#undef CM_TestBoxInBrush
#undef CM_TestCapsuleInCapsule
#undef CM_TestInLeaf
#undef CM_Trace
#undef CM_TraceBoundingBoxThroughCapsule
#undef CM_TraceCapsuleThroughCapsule
#undef CM_TracePointThroughPatchCollide
#undef CM_TraceThroughBrush
#undef CM_TraceThroughLeaf
#undef CM_TraceThroughPatch
#undef CM_TraceThroughPatchCollide
#undef CM_TraceThroughSphere
#undef CM_TraceThroughTree
#undef CM_TraceThroughVerticalCylinder
#undef CM_TransformedBoxTrace
#undef CM_TransformedPointContents
#undef CM_VectorDistanceSquared
#undef CM_WriteAreaBits
#undef CMod_LoadBrushSides
#undef CMod_LoadBrushes
#undef CMod_LoadEntityString
#undef CMod_LoadLeafBrushes
#undef CMod_LoadLeafSurfaces
#undef CMod_LoadLeafs
#undef CMod_LoadNodes
#undef CMod_LoadPatches
#undef CMod_LoadPlanes
#undef CMod_LoadShaders
#undef CMod_LoadSubmodels
#undef CMod_LoadVisibility
#undef CheckWinding
#undef ChopWinding
#undef ChopWindingInPlace
#undef ClipWindingEpsilon
#undef CopyWinding
#undef CreateRotationMatrix
#undef FreeWinding
#undef RemoveColinearPoints
#undef ReverseWinding
#undef RotatePoint
#undef SquareRootFloat
#undef TransposeMatrix
#undef WindingArea
#undef WindingBounds
#undef WindingCenter
#undef WindingOnPlaneSide
#undef WindingPlane
#undef box_brush
#undef box_model
#undef box_planes
#undef c_active_windings
#undef c_brush_traces
#undef c_patch_traces
#undef c_peak_windings
#undef c_pointcontents
#undef c_removed
#undef c_totalPatchBlocks
#undef c_totalPatchEdges
#undef c_totalPatchSurfaces
#undef c_traces
#undef c_winding_allocs
#undef c_winding_points
#undef cm
#undef cm_noAreas
#undef cm_noCurves
#undef cm_playerCurveClip
#undef cmod_base
#undef pw

/* ---- the Zig side (src/cm) ------------------------------------------------ */

extern clipMap_t cm;
void CM_LoadMap( const char *name, qboolean clientload, int *checksum );
clipHandle_t CM_InlineModel( int index );
clipHandle_t CM_TempBoxModel( const vec3_t mins, const vec3_t maxs, int capsule );
void CM_BoxTrace( trace_t *results, const vec3_t start, const vec3_t end, vec3_t mins, vec3_t maxs, clipHandle_t model, int brushmask, int capsule );
void CM_TransformedBoxTrace( trace_t *results, const vec3_t start, const vec3_t end, vec3_t mins, vec3_t maxs, clipHandle_t model, int brushmask, const vec3_t origin, const vec3_t angles, int capsule );
int CM_PointContents( const vec3_t p, clipHandle_t model );
int CM_TransformedPointContents( const vec3_t p, clipHandle_t model, const vec3_t origin, const vec3_t angles );
int CM_BoxBrushes( const vec3_t mins, const vec3_t maxs, cbrush_t **list, int listsize );
int CM_PointLeafnum( const vec3_t p );
int CM_BoxLeafnums( const vec3_t mins, const vec3_t maxs, int *list, int listsize, int *lastLeaf );
byte *CM_ClusterPVS( int cluster );
int CM_WriteAreaBits( byte *buffer, int area );
qboolean CM_AreasConnected( int area1, int area2 );
void CM_AdjustAreaPortalState( int area1, int area2, qboolean open );
void CM_ModelBounds( clipHandle_t model, vec3_t mins, vec3_t maxs );

/* ---- the engine, for both ------------------------------------------------- */

static byte *hunk;
static size_t hunk_used, hunk_size = (size_t)1 << 30;
static jmp_buf *cm_jmp;
static char cm_err[1024];
static const byte *file_data;
static int file_len;

void *Hunk_Alloc( int size, ha_pref preference ) {
	void *p;
	(void)preference;
	size = ( size + 31 ) & ~31;
	if ( size < 0 || hunk_size - hunk_used < (size_t)size ) {
		Com_Error( ERR_DROP, "Hunk_Alloc failed on %i", size );
	}
	p = hunk + hunk_used;
	hunk_used += size;
	return p;
}

/* Empties the hunk: both maps go. */
void cm_reset( void ) {
	if ( !hunk ) {
		hunk = calloc( 1, hunk_size );
	}
	memset( hunk, 0, hunk_used );
	hunk_used = 0;
}

int FS_ReadFile( const char *qpath, void **buffer ) {
	byte *b;
	(void)qpath;
	if ( !file_data ) {
		*buffer = NULL;
		return -1;
	}
	b = malloc( file_len + 1 );
	memcpy( b, file_data, file_len );
	b[file_len] = 0;
	*buffer = b;
	return file_len;
}

void FS_FreeFile( void *buffer ) {
	free( buffer );
}

void QDECL Com_Error( int code, const char *fmt, ... ) {
	va_list ap;
	(void)code;
	va_start( ap, fmt );
	vsnprintf( cm_err, sizeof( cm_err ), fmt, ap );
	va_end( ap );
	longjmp( *cm_jmp, 1 );
}

void QDECL Com_Printf( const char *fmt, ... ) {
	(void)fmt;
}

void QDECL Com_DPrintf( const char *fmt, ... ) {
	(void)fmt;
}

cvar_t *Cvar_Get( const char *name, const char *value, int flags ) {
	static cvar_t vars[8];
	static int n;
	int i;
	(void)flags;
	for ( i = 0; i < n; i++ ) {
		if ( !strcmp( vars[i].name, name ) ) {
			return &vars[i];
		}
	}
	vars[n].name = (char *)name;
	vars[n].integer = atoi( value );
	vars[n].value = (float)atof( value );
	return &vars[n++];
}

void *Z_Malloc( int size ) {
	return calloc( 1, size );
}

void Z_Free( void *p ) {
	free( p );
}

void BotDrawDebugPolygons( void (*drawPoly)(int color, int numPoints, float *points), int value ) {
	(void)drawPoly;
	(void)value;
}

void Q_strncpyz( char *dest, const char *src, int destsize ) {
	strncpy( dest, src, destsize - 1 );
	dest[destsize - 1] = 0;
}

/* ---- the test's entry points ----------------------------------------------- */

/* Loads `data` as map `name` on one side (ref: the C).  0, or -1 with
   cm_error() saying why. */
int cm_try_load( int ref, const char *name, const byte *data, int len, int clientload, int *checksum ) {
	jmp_buf jb;
	cm_jmp = &jb;
	file_data = data;
	file_len = len;
	cm_err[0] = 0;
	if ( setjmp( jb ) ) {
		return -1;
	}
	if ( ref ) {
		ref_CM_LoadMap( name, clientload, checksum );
	} else {
		CM_LoadMap( name, clientload, checksum );
	}
	return 0;
}

const char *cm_error( void ) {
	return cm_err;
}

size_t cm_hunk_used( void ) {
	return hunk_used;
}

static char diff[512];

#define DIFF( ... ) do { snprintf( diff, sizeof( diff ), __VA_ARGS__ ); return diff; } while ( 0 )

static const char *comparePatch( const cPatch_t *a, const cPatch_t *b ) {
	const patchCollide_t *p = a->pc, *q = b->pc;
	if ( a->contents != b->contents || a->surfaceFlags != b->surfaceFlags || a->checkcount != b->checkcount ) {
		DIFF( "patch flags" );
	}
	if ( !p != !q ) {
		DIFF( "patch collide" );
	}
	if ( !p ) {
		return NULL;
	}
	if ( memcmp( p->bounds, q->bounds, sizeof( p->bounds ) ) || p->numPlanes != q->numPlanes || p->numFacets != q->numFacets ||
		memcmp( p->planes, q->planes, p->numPlanes * sizeof( *p->planes ) ) ||
		memcmp( p->facets, q->facets, p->numFacets * sizeof( *p->facets ) ) ) {
		DIFF( "patch collide contents" );
	}
	return NULL;
}

/* The two collision maps, pointers as indexes: NULL if the same, else
   the first difference. */
const char *cm_compare( void ) {
	const clipMap_t *z = &cm, *r = &ref_cm;
	int i, j;

	if ( strcmp( z->name, r->name ) ) DIFF( "name" );
#define N( f ) if ( z->f != r->f ) DIFF( #f ": %d vs %d", (int)z->f, (int)r->f )
	N( numShaders ); N( numBrushSides ); N( numPlanes ); N( numNodes ); N( numLeafs ); N( numLeafBrushes );
	N( numLeafSurfaces ); N( numSubModels ); N( numBrushes ); N( numClusters ); N( clusterBytes ); N( vised );
	N( numEntityChars ); N( numAreas ); N( numSurfaces ); N( floodvalid ); N( checkcount );

	if ( memcmp( z->shaders, r->shaders, z->numShaders * sizeof( *z->shaders ) ) ) DIFF( "shaders" );
	if ( memcmp( z->planes, r->planes, ( z->numPlanes + BOX_PLANES ) * sizeof( *z->planes ) ) ) DIFF( "planes" );
	for ( i = 0; i < z->numNodes; i++ ) {
		if ( z->nodes[i].plane - z->planes != r->nodes[i].plane - r->planes ||
			memcmp( z->nodes[i].children, r->nodes[i].children, sizeof( z->nodes[i].children ) ) ) DIFF( "node %d", i );
	}
	if ( memcmp( z->leafs, r->leafs, z->numLeafs * sizeof( *z->leafs ) ) ) DIFF( "leafs" );
	if ( memcmp( z->leafbrushes, r->leafbrushes, ( z->numLeafBrushes + 1 ) * sizeof( int ) ) ) DIFF( "leafbrushes" );
	if ( memcmp( z->leafsurfaces, r->leafsurfaces, z->numLeafSurfaces * sizeof( int ) ) ) DIFF( "leafsurfaces" );
	for ( i = 0; i < z->numSubModels; i++ ) {
		const cmodel_t *a = &z->cmodels[i], *b = &r->cmodels[i];
		if ( memcmp( a->mins, b->mins, sizeof( a->mins ) ) || memcmp( a->maxs, b->maxs, sizeof( a->maxs ) ) ) DIFF( "model %d bounds", i );
		if ( a->leaf.numLeafBrushes != b->leaf.numLeafBrushes || a->leaf.numLeafSurfaces != b->leaf.numLeafSurfaces ||
			a->leaf.cluster != b->leaf.cluster || a->leaf.area != b->leaf.area ) DIFF( "model %d leaf", i );
		if ( i == 0 ) {
			if ( memcmp( &a->leaf, &b->leaf, sizeof( a->leaf ) ) ) DIFF( "world model leaf" );
			continue;
		}
		for ( j = 0; j < a->leaf.numLeafBrushes; j++ ) {
			if ( z->leafbrushes[a->leaf.firstLeafBrush + j] != r->leafbrushes[b->leaf.firstLeafBrush + j] ) DIFF( "model %d brushes", i );
		}
		for ( j = 0; j < a->leaf.numLeafSurfaces; j++ ) {
			if ( z->leafsurfaces[a->leaf.firstLeafSurface + j] != r->leafsurfaces[b->leaf.firstLeafSurface + j] ) DIFF( "model %d surfaces", i );
		}
	}
	for ( i = 0; i < z->numBrushes + BOX_BRUSHES; i++ ) {
		const cbrush_t *a = &z->brushes[i], *b = &r->brushes[i];
		if ( a->shaderNum != b->shaderNum || a->contents != b->contents || a->numsides != b->numsides ||
			a->checkcount != b->checkcount || memcmp( a->bounds, b->bounds, sizeof( a->bounds ) ) ||
			a->sides - z->brushsides != b->sides - r->brushsides ) DIFF( "brush %d", i );
	}
	for ( i = 0; i < z->numBrushSides + BOX_SIDES; i++ ) {
		const cbrushside_t *a = &z->brushsides[i], *b = &r->brushsides[i];
		if ( a->plane - z->planes != b->plane - r->planes || a->surfaceFlags != b->surfaceFlags || a->shaderNum != b->shaderNum ) DIFF( "brush side %d", i );
	}
	if ( memcmp( z->visibility, r->visibility, z->vised ? z->numClusters * z->clusterBytes : z->clusterBytes ) ) DIFF( "visibility" );
	if ( memcmp( z->entityString, r->entityString, z->numEntityChars ) ) DIFF( "entity string" );
	if ( memcmp( z->areas, r->areas, z->numAreas * sizeof( *z->areas ) ) ) DIFF( "areas" );
	if ( memcmp( z->areaPortals, r->areaPortals, z->numAreas * z->numAreas * sizeof( int ) ) ) DIFF( "area portals" );
	for ( i = 0; i < z->numSurfaces; i++ ) {
		const char *d;
		if ( !z->surfaces[i] != !r->surfaces[i] ) DIFF( "surface %d", i );
		if ( z->surfaces[i] && ( d = comparePatch( z->surfaces[i], r->surfaces[i] ) ) ) {
			char what[64];
			Q_strncpyz( what, d, sizeof( what ) );
			DIFF( "surface %d: %s", i, what );
		}
	}
	return NULL;
}

static unsigned rng;

static float frand( float lo, float hi ) {
	rng = rng * 1664525u + 1013904223u;
	return lo + ( hi - lo ) * ( ( rng >> 8 ) / 16777216.0f );
}

static int irand( int n ) {
	rng = rng * 1664525u + 1013904223u;
	return (int)( ( rng >> 8 ) % (unsigned)n );
}

/* A point in or near a box. */
static void nearBox( const vec3_t lo, const vec3_t hi, float pad, vec3_t out ) {
	int j;
	for ( j = 0; j < 3; j++ ) {
		out[j] = frand( lo[j] - pad, hi[j] + pad );
	}
}

static int sameTrace( const trace_t *a, const trace_t *b ) {
	return a->allsolid == b->allsolid && a->startsolid == b->startsolid &&
		!memcmp( &a->fraction, &b->fraction, sizeof( float ) ) && !memcmp( a->endpos, b->endpos, sizeof( a->endpos ) ) &&
		!memcmp( a->plane.normal, b->plane.normal, sizeof( a->plane.normal ) ) && !memcmp( &a->plane.dist, &b->plane.dist, sizeof( float ) ) &&
		a->plane.type == b->plane.type && a->plane.signbits == b->plane.signbits &&
		a->surfaceFlags == b->surfaceFlags && a->contents == b->contents && a->entityNum == b->entityNum;
}

/* Runs n random queries through both maps (or, with both 0, through the
   Zig one alone, which must survive them): box, point and capsule traces
   against the world, inline models and temporary boxes, point contents,
   leaves in a box, PVS rows and area bits.  NULL if all agree. */
const char *cm_compare_queries( unsigned seed, int n, int both ) {
	const clipMap_t *m = both ? &ref_cm : &cm;
	const cmodel_t *world = &m->cmodels[0];
	vec3_t lo, hi;
	int i, j;
	jmp_buf jb;
	cm_jmp = &jb;
	if ( setjmp( jb ) ) {
		DIFF( "query error: %s", cm_err );
	}
	rng = seed;
	for ( j = 0; j < 3; j++ ) {
		float pad = ( world->maxs[j] - world->mins[j] ) * 0.1f + 64;
		lo[j] = world->mins[j] - pad;
		hi[j] = world->maxs[j] + pad;
	}
	for ( i = 0; i < n; i++ ) {
		vec3_t start, end, mins, maxs, origin, angles;
		trace_t tz, tr;
		int model = 0, capsule = irand( 4 ) == 0, mask = irand( 3 ) ? -1 : 1, kind = irand( 10 );
		int lz[128], lr[128], lastz, lastr, nz, nr, leaf, nullBox;
		for ( j = 0; j < 3; j++ ) {
			start[j] = frand( lo[j], hi[j] );
			end[j] = irand( 2 ) ? frand( lo[j], hi[j] ) : start[j] + frand( -256, 256 );
			mins[j] = irand( 4 ) ? -frand( 0, 48 ) : 0;
			maxs[j] = irand( 4 ) ? frand( 0, 48 ) : 0;
			origin[j] = frand( -64, 64 );
			angles[j] = frand( -180, 180 );
		}
		/* Now and then a start on a brush's face (the brushes of generated
		   maps have axial sides at their bounds), where the point tests'
		   < and <= part. */
		if ( 0 < m->numBrushes && irand( 4 ) == 0 ) {
			const cbrush_t *b = &m->brushes[irand( m->numBrushes )];
			for ( j = 0; j < 3; j++ ) start[j] = frand( b->bounds[0][j], b->bounds[1][j] );
			j = irand( 3 );
			start[j] = b->bounds[irand( 2 )][j];
			/* Or the box flush with the face, perhaps just off it. */
			if ( irand( 2 ) ) {
				start[j] = irand( 2 ) ? b->bounds[1][j] - mins[j] : b->bounds[0][j] - maxs[j];
				if ( irand( 2 ) ) {
					start[j] += frand( -0.25f, 0.25f );
				}
			}
		}
		/* Position tests (no move), points, and NULL for a zero box. */
		if ( irand( 6 ) == 0 ) {
			VectorCopy( start, end );
		}
		if ( irand( 8 ) == 0 ) {
			VectorClear( mins );
			VectorClear( maxs );
		}
		nullBox = irand( 16 ) == 0;
		if ( ( kind < 2 || kind == 3 ) && 1 < m->numSubModels ) {
			model = 1 + irand( m->numSubModels - 1 );
			if ( CM_InlineModel( model ) != ( both ? ref_CM_InlineModel( model ) : model ) ) DIFF( "inline model %d", model );
		} else if ( kind == 2 || kind == 4 ) {
			vec3_t bmin, bmax;
			for ( j = 0; j < 3; j++ ) {
				bmin[j] = start[j] - frand( 1, 64 );
				bmax[j] = start[j] + frand( 1, 64 );
			}
			model = CM_TempBoxModel( bmin, bmax, capsule );
			if ( both && model != ref_CM_TempBoxModel( bmin, bmax, capsule ) ) DIFF( "temp box model" );
			/* A capsule handle reaches CM_ClipHandleToModel, which takes it
			   only in maps of over 254 models (with model 254's bounds as
			   the capsule's): else trace the box's instead. */
			model = m->numSubModels <= CAPSULE_MODEL_HANDLE || irand( 2 ) ? BOX_MODEL_HANDLE : CAPSULE_MODEL_HANDLE;
		}
		/* In maps of over 254 models, half the model traces take model
		   254 as the capsule handle. */
		if ( model && CAPSULE_MODEL_HANDLE < m->numSubModels && irand( 2 ) ) {
			model = CAPSULE_MODEL_HANDLE;
		}
		/* Most traces against a model start and end near it (random ones
		   would miss its few brushes), and some against the world near a
		   patch. */
		if ( model && irand( 4 ) ) {
			vec3_t bmins, bmaxs;
			CM_ModelBounds( model, bmins, bmaxs );
			nearBox( bmins, bmaxs, 64, start );
			if ( irand( 3 ) ) {
				nearBox( bmins, bmaxs, 64, end );
			} else {
				VectorCopy( start, end );
			}
			if ( kind == 3 || kind == 4 ) {
				VectorAdd( start, origin, start );
				VectorAdd( end, origin, end );
			}
		} else if ( !model && 0 < m->numSurfaces && irand( 4 ) == 0 ) {
			const cPatch_t *p = m->surfaces[irand( m->numSurfaces )];
			if ( p && p->pc ) {
				nearBox( p->pc->bounds[0], p->pc->bounds[1], 32, start );
				if ( irand( 2 ) ) {
					nearBox( p->pc->bounds[0], p->pc->bounds[1], 32, end );
				} else {
					VectorCopy( start, end );
				}
			}
		}
		if ( ( kind == 3 || kind == 4 ) && model ) {
			CM_TransformedBoxTrace( &tz, start, end, nullBox ? NULL : mins, nullBox ? NULL : maxs, model, mask, origin, angles, capsule );
			if ( both ) ref_CM_TransformedBoxTrace( &tr, start, end, nullBox ? NULL : mins, nullBox ? NULL : maxs, model, mask, origin, angles, capsule );
		} else {
			CM_BoxTrace( &tz, start, end, nullBox ? NULL : mins, nullBox ? NULL : maxs, model, mask, capsule );
			if ( both ) ref_CM_BoxTrace( &tr, start, end, nullBox ? NULL : mins, nullBox ? NULL : maxs, model, mask, capsule );
		}
		if ( both && !sameTrace( &tz, &tr ) ) DIFF( "trace %d (model %d, capsule %d): fraction %g vs %g", i, model, capsule, tz.fraction, tr.fraction );
		j = CM_PointContents( start, model );
		if ( both && j != ref_CM_PointContents( start, model ) ) DIFF( "point contents %d", i );
		j = CM_TransformedPointContents( start, model, origin, angles );
		if ( both && j != ref_CM_TransformedPointContents( start, model, origin, angles ) ) DIFF( "transformed point contents %d", i );

		leaf = CM_PointLeafnum( start );
		if ( both && leaf != ref_CM_PointLeafnum( start ) ) DIFF( "point leaf %d", i );
		{
			int cluster = m->leafs[leaf].cluster, area = m->leafs[leaf].area;
			byte az[MAX_MAP_AREA_BYTES], ar[MAX_MAP_AREA_BYTES];
			const byte *pvs = CM_ClusterPVS( cluster );
			volatile byte sink = 0;
			for ( j = 0; j < m->clusterBytes; j++ ) sink ^= pvs[j];
			if ( both && memcmp( pvs, ref_CM_ClusterPVS( cluster ), m->clusterBytes ) ) DIFF( "PVS of cluster %d", cluster );
			memset( az, 0, sizeof( az ) );
			memset( ar, 0, sizeof( ar ) );
			nz = CM_WriteAreaBits( az, area );
			if ( MAX_MAP_AREA_BYTES < nz ) DIFF( "area bits: %d bytes", nz );
			if ( both && ( nz != ref_CM_WriteAreaBits( ar, area ) || memcmp( az, ar, sizeof( az ) ) ) ) DIFF( "area bits of %d", area );
		}
		for ( j = 0; j < 3; j++ ) {
			mins[j] = start[j] - frand( 0, 512 );
			maxs[j] = start[j] + frand( 0, 512 );
		}
		/* Or a box around a brush, touching one of its faces. */
		if ( 0 < m->numBrushes && irand( 4 ) == 0 ) {
			const cbrush_t *b = &m->brushes[irand( m->numBrushes )];
			for ( j = 0; j < 3; j++ ) {
				mins[j] = b->bounds[0][j] - frand( 0, 32 );
				maxs[j] = b->bounds[1][j] + frand( 0, 32 );
			}
			j = irand( 3 );
			if ( irand( 2 ) ) {
				mins[j] = b->bounds[1][j];
			} else {
				maxs[j] = b->bounds[0][j];
			}
		}
		nz = CM_BoxLeafnums( mins, maxs, lz, 128, &lastz );
		if ( both ) {
			nr = ref_CM_BoxLeafnums( mins, maxs, lr, 128, &lastr );
			if ( nz != nr || lastz != lastr || memcmp( lz, lr, nz * sizeof( int ) ) ) DIFF( "box leaves %d", i );
		}
		{
			cbrush_t *bz[64], *br[64];
			int k, size = 1 + irand( 64 );
			nz = CM_BoxBrushes( mins, maxs, bz, size );
			if ( both ) {
				nr = ref_CM_BoxBrushes( mins, maxs, br, size );
				if ( nz != nr ) DIFF( "box brushes %d: %d vs %d", i, nz, nr );
				for ( k = 0; k < nz; k++ ) {
					if ( bz[k] - cm.brushes != br[k] - ref_cm.brushes ) DIFF( "box brush %d of %d", k, i );
				}
			}
		}
		{
			int a1 = irand( m->numAreas + 1 ) - 1, a2 = irand( m->numAreas + 1 ) - 1;
			j = CM_AreasConnected( a1, a2 );
			if ( both && j != ref_CM_AreasConnected( a1, a2 ) ) DIFF( "areas %d and %d connected", a1, a2 );
		}
	}
	return NULL;
}

/* Opens or closes a portal between two areas on both sides. */
const char *cm_adjust_portal( int a1, int a2, int open ) {
	jmp_buf jb;
	cm_jmp = &jb;
	if ( setjmp( jb ) ) {
		DIFF( "portal error: %s", cm_err );
	}
	CM_AdjustAreaPortalState( a1, a2, open );
	ref_CM_AdjustAreaPortalState( a1, a2, open );
	if ( CM_AreasConnected( a1, a2 ) != ref_CM_AreasConnected( a1, a2 ) ) DIFF( "areas connected" );
	return NULL;
}

/* For checking src/cm/load.zig's view of cm_local.h. */
const int cm_layout[] = {
	sizeof( clipMap_t ), offsetof( clipMap_t, numShaders ), offsetof( clipMap_t, shaders ), offsetof( clipMap_t, planes ),
	offsetof( clipMap_t, cmodels ), offsetof( clipMap_t, numClusters ), offsetof( clipMap_t, visibility ),
	offsetof( clipMap_t, vised ), offsetof( clipMap_t, entityString ), offsetof( clipMap_t, areaPortals ),
	offsetof( clipMap_t, surfaces ), offsetof( clipMap_t, floodvalid ), offsetof( clipMap_t, checkcount ),
	sizeof( cplane_t ), sizeof( cNode_t ), sizeof( cLeaf_t ), sizeof( cmodel_t ), sizeof( cbrushside_t ),
	sizeof( cbrush_t ), offsetof( cbrush_t, sides ), offsetof( cbrush_t, checkcount ), sizeof( cPatch_t ),
	offsetof( cPatch_t, pc ), sizeof( cArea_t ), sizeof( dshader_t ),
};

/* For checking src/cm/query.zig's view of cm_local.h and q_shared.h. */
const int cm_query_layout[] = {
	sizeof( leafList_t ), offsetof( leafList_t, list ), offsetof( leafList_t, bounds ), offsetof( leafList_t, lastLeaf ),
	offsetof( leafList_t, storeLeafs ), sizeof( cvar_t ), offsetof( cvar_t, integer ),
};

/* Sets cm_noAreas, which both sides read through the same Cvar_Get. */
void cm_set_no_areas( int on ) {
	Cvar_Get( "cm_noAreas", "0", 0 )->integer = on;
}

/* Sets cm_noCurves, likewise. */
void cm_set_no_curves( int on ) {
	Cvar_Get( "cm_noCurves", "0", 0 )->integer = on;
}

/* For checking src/cm/boxtrace.zig's view of cm_local.h and q_shared.h. */
const int cm_trace_layout[] = {
	sizeof( traceWork_t ), offsetof( traceWork_t, offsets ), offsetof( traceWork_t, maxOffset ),
	offsetof( traceWork_t, modelOrigin ), offsetof( traceWork_t, isPoint ), offsetof( traceWork_t, trace ),
	offsetof( traceWork_t, sphere ), sizeof( trace_t ), offsetof( trace_t, plane ), offsetof( trace_t, entityNum ),
	sizeof( sphere_t ),
};

/* The Zig side's patch collision data indexes only its own planes and
   arrays (checked for damaged maps: cm_patch.c reads them on every trace). */
const char *cm_check_patches( void ) {
	static char msg[256];
	int i, j, k;

	for ( i = 0 ; i < cm.numSurfaces ; i++ ) {
		const cPatch_t *p = cm.surfaces[i];
		const patchCollide_t *pc;

		if ( !p ) continue;
		pc = p->pc;
		if ( !pc ) { snprintf( msg, sizeof msg, "patch %d: no collision data", i ); return msg; }
		if ( pc->numPlanes < 0 || pc->numPlanes > MAX_PATCH_PLANES || pc->numFacets < 0 || pc->numFacets > MAX_FACETS ) {
			snprintf( msg, sizeof msg, "patch %d: %d planes, %d facets", i, pc->numPlanes, pc->numFacets );
			return msg;
		}
		for ( j = 0 ; j < pc->numFacets ; j++ ) {
			const facet_t *f = &pc->facets[j];
			if ( f->surfacePlane < 0 || f->surfacePlane >= pc->numPlanes || f->numBorders < 0 || f->numBorders > 4 + 6 + 16 ) {
				snprintf( msg, sizeof msg, "patch %d facet %d: plane %d of %d, %d borders", i, j, f->surfacePlane, pc->numPlanes, f->numBorders );
				return msg;
			}
			for ( k = 0 ; k < f->numBorders ; k++ ) {
				if ( f->borderPlanes[k] < 0 || f->borderPlanes[k] >= pc->numPlanes ) {
					snprintf( msg, sizeof msg, "patch %d facet %d border %d: plane %d of %d", i, j, k, f->borderPlanes[k], pc->numPlanes );
					return msg;
				}
			}
		}
	}
	return NULL;
}

/* ---- curved surfaces, for the patch test ------------------------------------ */

void ref_CM_DrawDebugSurface( void (*drawPoly)(int color, int numPoints, float *points) );
struct patchCollide_s *CM_GeneratePatchCollide( int width, int height, vec3_t *points );
void CM_ClearLevelPatches( void );
extern cvar_t *cm_playerCurveClip;

/* Generates a patch's collision data on one side (ref: the C).  0, or -1
   with cm_error() saying why. */
int cm_try_patch( int ref, int width, int height, vec3_t *points, patchCollide_t **out ) {
	jmp_buf jb;
	cm_jmp = &jb;
	cm_err[0] = 0;
	*out = NULL;
	if ( setjmp( jb ) ) {
		return -1;
	}
	*out = ref ? ref_CM_GeneratePatchCollide( width, height, points ) : CM_GeneratePatchCollide( width, height, points );
	return 0;
}

/* NULL if the two sides' patches are the same. */
const char *cm_compare_patch_collide( const patchCollide_t *p, const patchCollide_t *q ) {
	if ( memcmp( p->bounds, q->bounds, sizeof( p->bounds ) ) ) {
		DIFF( "bounds" );
	}
	if ( p->numPlanes != q->numPlanes || memcmp( p->planes, q->planes, p->numPlanes * sizeof( *p->planes ) ) ) {
		DIFF( "planes (%d vs %d)", p->numPlanes, q->numPlanes );
	}
	if ( p->numFacets != q->numFacets || memcmp( p->facets, q->facets, p->numFacets * sizeof( *p->facets ) ) ) {
		DIFF( "facets (%d vs %d)", p->numFacets, q->numFacets );
	}
	return NULL;
}

/* Both sides read cm_playerCurveClip; a map load sets it, this does
   without one. */
void cm_set_curve_clip( int on ) {
	cvar_t *v = Cvar_Get( "cm_playerCurveClip", "1", 0 );
	v->integer = on;
	ref_cm_playerCurveClip = v;
	cm_playerCurveClip = v;
}

/* r_debugSurface: 1 draws the patch last hit. */
void cm_set_debug_surface( int value ) {
	Cvar_Get( "r_debugSurface", "0", 0 )->integer = value;
}

/* Forgets the patches last hit, before the hunk holding them goes. */
void cm_clear_level_patches( void ) {
	ref_CM_ClearLevelPatches();
	CM_ClearLevelPatches();
}
