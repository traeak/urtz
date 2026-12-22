/*
 * Adding MD3 models to the scene, two ways, for src/render/mesh_test.zig:
 * the original code/renderer/tr_mesh.c (its symbols renamed ref_*) and the
 * Zig port (src/render/mesh.zig), over
 * stubs of the rest of the renderer.
 *
 * The test sets the scene up (models, shaders, skins, the view, fogs,
 * cvars); x_run() adds one entity on either side and returns a log of what
 * that side asked of the renderer (culls, lighting, draw surfaces, prints)
 * with the cull counters and the entity's frames after.  The cull stubs
 * answer from a hash of what they are asked, so both sides get the same
 * answers to the same questions.
 */
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define R_AddMD3Surfaces ref_R_AddMD3Surfaces
#define R_ComputeLOD ref_R_ComputeLOD
#define R_ComputeFogNum ref_R_ComputeFogNum
#include "../code/renderer/tr_mesh.c"
#undef R_AddMD3Surfaces
#undef R_ComputeLOD
#undef R_ComputeFogNum

/* The Zig side. */
void R_AddMD3Surfaces( trRefEntity_t *ent );
int R_ComputeLOD( trRefEntity_t *ent );

/* ---- text out ------------------------------------------------------------ */

static char log_buf[1 << 16];
static size_t log_len;

static void logf_( const char *fmt, ... ) {
	va_list ap;
	int n;
	va_start( ap, fmt );
	n = vsnprintf( log_buf + log_len, sizeof log_buf - log_len, fmt, ap );
	va_end( ap );
	if ( n < 0 || (size_t)n >= sizeof log_buf - log_len ) {
		fprintf( stderr, "log full\n" );
		abort();
	}
	log_len += n;
}

static unsigned fbits( float f ) {
	unsigned u;
	memcpy( &u, &f, sizeof u );
	return u;
}

/* ---- the engine and the renderer --------------------------------------- */

trGlobals_t tr;
glconfig_t glConfig;
refimport_t ri;

static cvar_t lodscale_cv, lodbias_cv, shadows_cv;
cvar_t *r_lodscale = &lodscale_cv;
cvar_t *r_lodbias = &lodbias_cv;
cvar_t *r_shadows = &shadows_cv;

void QDECL Com_Error( int level, const char *fmt, ... ) {
	(void)level; (void)fmt;
	fprintf( stderr, "unexpected Com_Error\n" );
	abort();
}

void QDECL Com_Printf( const char *fmt, ... ) {
	(void)fmt;
}

static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char msg[4096];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "print %d %s", level, msg );
}

static unsigned cull_seed;

static unsigned mix( unsigned h, unsigned v ) {
	h ^= v;
	h *= 0x9e3779b1u;
	return h ^ ( h >> 15 );
}

int R_CullLocalPointAndRadius( vec3_t origin, float radius ) {
	unsigned h = mix( mix( mix( mix( cull_seed, fbits( origin[0] ) ), fbits( origin[1] ) ), fbits( origin[2] ) ), fbits( radius ) );
	int r = h % 3;
	logf_( "sphere %08x %08x %08x %08x -> %d\n", fbits( origin[0] ), fbits( origin[1] ), fbits( origin[2] ), fbits( radius ), r );
	return r;
}

int R_CullLocalBox( vec3_t bounds[2] ) {
	unsigned h = mix( cull_seed, 77 );
	int i, r;
	logf_( "box" );
	for ( i = 0; i < 6; i++ ) {
		h = mix( h, fbits( bounds[i / 3][i % 3] ) );
		logf_( " %08x", fbits( bounds[i / 3][i % 3] ) );
	}
	r = h % 3;
	logf_( " -> %d\n", r );
	return r;
}

void R_SetupEntityLighting( const trRefdef_t *refdef, trRefEntity_t *ent ) {
	logf_( "lighting %d\n", refdef == &tr.refdef );
	(void)ent;
}

/* Where a draw surface is: the level of detail and offset in it. */
void R_AddDrawSurf( surfaceType_t *surface, shader_t *shader, int fogIndex, int dlightMap ) {
	model_t *mod = tr.currentModel;
	int k;
	for ( k = 0; k < mod->numLods; k++ ) {
		byte *base = (byte *)mod->md3[k];
		if ( base <= (byte *)surface && (byte *)surface < base + mod->md3[k]->ofsEnd ) {
			logf_( "drawsurf lod %d at %d, %s fog %d dlight %d\n", k, (int)( (byte *)surface - base ), shader->name, fogIndex, dlightMap );
			return;
		}
	}
	logf_( "drawsurf OUTSIDE THE MODEL\n" );
}

shader_t *R_GetShaderByHandle( qhandle_t h ) {
	logf_( "shader by handle %d\n", h );
	if ( h < 0 || h >= tr.numShaders ) {
		return tr.defaultShader;
	}
	return tr.shaders[h];
}

skin_t *R_GetSkinByHandle( qhandle_t h ) {
	logf_( "skin by handle %d\n", h );
	if ( h < 1 || h >= tr.numSkins ) {
		return tr.skins[0];
	}
	return tr.skins[h];
}

/* ---- the scene ---------------------------------------------------------- */

#define X_SHADERS 40
static shader_t x_shaders[X_SHADERS + 2];
static skin_t x_skins[8];
static skinSurface_t x_skin_surfaces[8][MD3_MAX_SURFACES];
static model_t x_model;
static world_t x_world;
static fog_t x_fogs[16];

/* n shaders: tr.shaders[0] is the default one; sort[i] 1 for opaque,
   isdefault[i] for a shader that was not found. */
void x_shaders_( int n, const int *opaque, const int *isdefault ) {
	int i;
	memset( x_shaders, 0, sizeof x_shaders );
	for ( i = 0; i < n + 2; i++ ) {
		shader_t *sh = &x_shaders[i];
		snprintf( sh->name, sizeof sh->name, i < n ? "shader%d" : i == n ? "shadow" : "projectionShadow", i );
		sh->index = i;
		sh->sort = ( i < n ? opaque[i] : 1 ) ? SS_OPAQUE : i & 1 ? SS_ENVIRONMENT : SS_BLEND0; /* either side of it */
		sh->defaultShader = i < n ? isdefault[i] : 0;
		if ( i < n ) {
			tr.shaders[i] = sh;
		}
	}
	tr.numShaders = n;
	tr.defaultShader = &x_shaders[0];
	tr.shadowShader = &x_shaders[n];
	tr.projectionShadowShader = &x_shaders[n + 1];
}

/* Skin h (1 to 7; skin 0 is the default one) with n surfaces. */
void x_skin( int h, const char *name, int n, const char *const *names, const int *shaders ) {
	skin_t *skin = &x_skins[h];
	int j;
	memset( skin, 0, sizeof *skin );
	Q_strncpyz( skin->name, name, sizeof skin->name );
	skin->numSurfaces = n;
	for ( j = 0; j < n; j++ ) {
		skin->surfaces[j] = &x_skin_surfaces[h][j];
		Q_strncpyz( skin->surfaces[j]->name, names[j], sizeof skin->surfaces[j]->name );
		skin->surfaces[j]->shader = tr.shaders[shaders[j]];
	}
	tr.skins[h] = skin;
}

/* Fills skin h's every slot (names matching no surface) and says it has n
   surfaces, past what skin_t holds. */
void x_skin_claims( int h, int n ) {
	int j;
	for ( j = x_skins[h].numSurfaces; j < MD3_MAX_SURFACES; j++ ) {
		x_skins[h].surfaces[j] = &x_skin_surfaces[h][j];
		strcpy( x_skin_surfaces[h][j].name, "nothing" );
		x_skin_surfaces[h][j].shader = tr.shaders[1];
	}
	x_skins[h].numSurfaces = n;
}

void x_num_skins( int n ) {
	tr.skins[0] = &x_skins[0];
	strcpy( x_skins[0].name, "default" );
	tr.numSkins = n;
}

void x_model_( const char *name, int numLods, md3Header_t *const *levels ) {
	int k;
	memset( &x_model, 0, sizeof x_model );
	Q_strncpyz( x_model.name, name, sizeof x_model.name );
	x_model.type = MOD_MESH;
	x_model.numLods = numLods;
	for ( k = 0; k < numLods; k++ ) {
		x_model.md3[k] = levels[k];
	}
	tr.currentModel = &x_model;
}

void x_view( const float *axis0, const float *origin, const float *projection, int isPortal, int rdflags ) {
	VectorCopy( axis0, tr.viewParms.or.axis[0] );
	VectorCopy( origin, tr.viewParms.or.origin );
	memcpy( tr.viewParms.projectionMatrix, projection, sizeof tr.viewParms.projectionMatrix );
	tr.viewParms.isPortal = isPortal;
	tr.refdef.rdflags = rdflags;
}

void x_view_axis( float *axis0 ) {
	VectorCopy( tr.viewParms.or.axis[0], axis0 );
}

/* n fogs (fog 0 is unused, as in a map), each 6 floats of bounds; n < 0 for
   no world. */
void x_fogs_( int n, const float *bounds ) {
	int i;
	if ( n < 0 ) {
		tr.world = NULL;
		return;
	}
	memset( &x_world, 0, sizeof x_world );
	memset( x_fogs, 0, sizeof x_fogs );
	for ( i = 0; i < n; i++ ) {
		memcpy( x_fogs[i].bounds, bounds + 6 * i, 6 * sizeof( float ) );
	}
	x_world.numfogs = n;
	x_world.fogs = x_fogs;
	tr.world = &x_world;
}

void x_cvars( float lodscale, int lodbias, int shadows, unsigned seed ) {
	lodscale_cv.value = lodscale;
	lodbias_cv.integer = lodbias;
	shadows_cv.integer = shadows;
	cull_seed = seed;
	ri.Printf = stub_Printf;
}

void x_lodbias( int bias ) {
	lodbias_cv.integer = bias;
}

static void __attribute__((noinline)) poison_stack( void ) {
	volatile byte junk[65536];
	int k;
	for ( k = 0; k < (int)sizeof junk; k++ ) {
		junk[k] = (byte)( 0xa5 ^ k );
	}
}

/* Adds the entity on the reference (ref) or the port; returns the log. */
const char *x_run( int ref, const refEntity_t *e ) {
	trRefEntity_t ent;
	memset( &ent, 0, sizeof ent );
	ent.e = *e;
	log_len = 0;
	log_buf[0] = 0;
	memset( &tr.pc, 0, sizeof tr.pc );
	poison_stack();
	if ( ref ) {
		ref_R_AddMD3Surfaces( &ent );
	} else {
		R_AddMD3Surfaces( &ent );
	}
	logf_( "counts %d %d %d %d %d %d frames %d %d\n",
		tr.pc.c_sphere_cull_md3_in, tr.pc.c_sphere_cull_md3_clip, tr.pc.c_sphere_cull_md3_out,
		tr.pc.c_box_cull_md3_in, tr.pc.c_box_cull_md3_clip, tr.pc.c_box_cull_md3_out,
		ent.e.frame, ent.e.oldframe );
	return log_buf;
}

/* R_ComputeLOD on either side. */
int x_lod( int ref, const refEntity_t *e ) {
	trRefEntity_t ent;
	memset( &ent, 0, sizeof ent );
	ent.e = *e;
	return ref ? ref_R_ComputeLOD( &ent ) : R_ComputeLOD( &ent );
}

/* Layouts and constants the port mirrors. */
const int x_layout[] = {
	sizeof( refEntity_t ), offsetof( refEntity_t, renderfx ), offsetof( refEntity_t, nonNormalizedAxes ),
	offsetof( refEntity_t, origin ), offsetof( refEntity_t, frame ), offsetof( refEntity_t, oldframe ),
	offsetof( refEntity_t, skinNum ), offsetof( refEntity_t, customSkin ), offsetof( refEntity_t, customShader ),
	offsetof( refEntity_t, shaderRGBA ), offsetof( refEntity_t, rotation ),
	offsetof( trRefEntity_t, e ),
	sizeof( skinSurface_t ), offsetof( skinSurface_t, shader ),
	sizeof( skin_t ), offsetof( skin_t, numSurfaces ), offsetof( skin_t, surfaces ),
	offsetof( frontEndCounters_t, c_sphere_cull_md3_clip ) - offsetof( frontEndCounters_t, c_sphere_cull_md3_in ),
	offsetof( frontEndCounters_t, c_sphere_cull_md3_out ) - offsetof( frontEndCounters_t, c_sphere_cull_md3_in ),
	offsetof( frontEndCounters_t, c_box_cull_md3_in ) - offsetof( frontEndCounters_t, c_sphere_cull_md3_in ),
	offsetof( frontEndCounters_t, c_box_cull_md3_clip ) - offsetof( frontEndCounters_t, c_sphere_cull_md3_in ),
	offsetof( frontEndCounters_t, c_box_cull_md3_out ) - offsetof( frontEndCounters_t, c_sphere_cull_md3_in ),
	MD3_MAX_SURFACES, PRINT_DEVELOPER,
	RF_THIRD_PERSON, RF_DEPTHHACK, RF_NOSHADOW, RF_SHADOW_PLANE, RF_WRAP_FRAMES, RDF_NOWORLDMODEL,
	CULL_IN, CULL_CLIP, CULL_OUT,
};
const int x_layout_len = sizeof( x_layout ) / sizeof( x_layout[0] );
