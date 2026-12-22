/*
 * Model loading, two ways, for src/render/model_test.zig: the original
 * code/renderer/tr_model.c (its symbols renamed ref_*) and the Zig port
 * (src/render/model.zig), over stubs of the rest of the renderer.
 *
 * The stubs log what each side asks of the renderer (files read, shaders
 * found, messages) so the two logs can be compared; m_dump() writes the
 * model table as text, each model's data as a hash of its bytes, levels of
 * detail as which data they share.  m_call() runs one operation on either
 * side, catching ri.Error.
 */
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define loadmodel ref_loadmodel
#define R_GetModelByHandle ref_R_GetModelByHandle
#define R_AllocModel ref_R_AllocModel
#define RE_RegisterModel ref_RE_RegisterModel
#define RE_BeginRegistration ref_RE_BeginRegistration
#define R_ModelInit ref_R_ModelInit
#define R_Modellist_f ref_R_Modellist_f
#define R_LerpTag ref_R_LerpTag
#define R_ModelBounds ref_R_ModelBounds
#include "../code/renderer/tr_model.c"
#undef loadmodel
#undef R_GetModelByHandle
#undef R_AllocModel
#undef RE_RegisterModel
#undef RE_BeginRegistration
#undef R_ModelInit
#undef R_Modellist_f
#undef R_LerpTag
#undef R_ModelBounds

/* The Zig side. */
model_t *R_GetModelByHandle( qhandle_t index );
model_t *R_AllocModel( void );
qhandle_t RE_RegisterModel( const char *name );
void R_ModelInit( void );
void RE_BeginRegistration( glconfig_t *glconfigOut );
void R_Modellist_f( void );
int R_LerpTag( orientation_t *tag, qhandle_t handle, int startFrame, int endFrame, float frac, const char *tagName );
void R_ModelBounds( qhandle_t handle, vec3_t mins, vec3_t maxs );

/* ---- text out ------------------------------------------------------------ */

typedef struct {
	char *buf;
	size_t len, cap;
} text_t;

static void tprintf( text_t *t, const char *fmt, ... ) {
	va_list ap;
	int n;

	for ( ;; ) {
		size_t room = t->cap - t->len;
		va_start( ap, fmt );
		n = vsnprintf( t->buf ? t->buf + t->len : NULL, room, fmt, ap );
		va_end( ap );
		if ( n >= 0 && (size_t)n < room ) {
			t->len += n;
			return;
		}
		t->cap = t->cap * 2 + n + 4096;
		t->buf = realloc( t->buf, t->cap );
	}
}

static text_t log_text, dump_text;

#define logf_( ... ) tprintf( &log_text, __VA_ARGS__ )

/* ---- the engine and the renderer --------------------------------------- */

trGlobals_t tr;
glconfig_t glConfig;
refimport_t ri;

static jmp_buf m_jmp;
static int m_jmp_armed;
static char m_err[4096];

static void QDECL stub_Error( int level, const char *fmt, ... ) {
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( m_err, sizeof m_err, fmt, ap );
	va_end( ap );
	logf_( "error %d %s\n", level, m_err );
	if ( !m_jmp_armed ) {
		fprintf( stderr, "unexpected error: %s\n", m_err );
		abort();
	}
	longjmp( m_jmp, 1 );
}

void QDECL Com_Error( int level, const char *fmt, ... ) {
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( m_err, sizeof m_err, fmt, ap );
	va_end( ap );
	logf_( "com_error %d %s\n", level, m_err );
	if ( !m_jmp_armed ) {
		abort();
	}
	longjmp( m_jmp, 1 );
}

void QDECL Com_Printf( const char *fmt, ... ) {
	char msg[8192];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "com %s", msg );
}

static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char msg[8192];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "print %d %s", level, msg );
}

/* What RE_BeginRegistration calls (on both sides). */
void R_Init( void ) { logf_( "R_Init\n" ); glConfig.vidWidth = 1280; }
void R_ClearFlares( void ) { logf_( "R_ClearFlares\n" ); }
void RE_ClearScene( void ) { logf_( "RE_ClearScene\n" ); }
void RE_StretchPic( float x, float y, float w, float h, float s1, float t1, float s2, float t2, qhandle_t hShader ) {
	logf_( "RE_StretchPic %g %g %g %g %g %g %g %g %d, registered %d\n", x, y, w, h, s1, t1, s2, t2, hShader, tr.registered );
}
void R_SyncRenderThread( void ) { logf_( "sync\n" ); }

/* The hunk: zeroed blocks, each followed by 16 bytes that change from block
   to block, so a read past one shows. */
static byte *hunk;
static size_t hunk_used, hunk_size = (size_t)1 << 28;
static unsigned hunk_blocks;

static void *stub_Hunk_Alloc( int size, ha_pref pref ) {
	byte *p;
	size_t n;
	int k;
	(void)pref;
	if ( !hunk ) {
		hunk = calloc( hunk_size, 1 );
	}
	if ( size < 0 ) {
		stub_Error( ERR_DROP, "Hunk_Alloc: negative size %d", size );
	}
	n = ( (size_t)size + 16 + 31 ) & ~(size_t)31;
	if ( hunk_used + n > hunk_size ) {
		stub_Error( ERR_DROP, "Hunk_Alloc failed on %i", size );
	}
	p = hunk + hunk_used;
	hunk_used += n;
	hunk_blocks++;
	for ( k = 0; k < 16; k++ ) {
		p[size + k] = (byte)( hunk_blocks * 131 + k * 7 + 1 );
	}
	return p;
}

/* The files: n names with their bytes. */
static int fs_count;
static const char **fs_names;
static const byte **fs_data;
static const int *fs_lens;
static int files_out;

static int stub_FS_ReadFile( const char *name, void **buf ) {
	int i;
	logf_( "read %s\n", name );
	for ( i = 0; i < fs_count; i++ ) {
		/* (as in a pk3, case does not matter) */
		if ( !Q_stricmp( fs_names[i], name ) ) {
			/* as the engine: one more byte, 0 */
			byte *p = malloc( fs_lens[i] + 1 );
			memcpy( p, fs_data[i], fs_lens[i] );
			p[fs_lens[i]] = 0;
			*buf = p;
			files_out++;
			return fs_lens[i];
		}
	}
	*buf = NULL;
	return -1;
}

static void stub_FS_FreeFile( void *buf ) {
	free( buf );
	files_out--;
}

/* Shaders: an index for each name; a name with "missing" in it gets the
   default shader. */
#define MAX_STUB_SHADERS 4096
static shader_t *stub_shaders[MAX_STUB_SHADERS];
static int num_stub_shaders;

shader_t *R_FindShader( const char *name, int lightmapIndex, qboolean mipRawImage ) {
	int i;
	shader_t *sh;
	logf_( "shader %s %d %d\n", name, lightmapIndex, mipRawImage );
	for ( i = 0; i < num_stub_shaders; i++ ) {
		if ( !strcmp( stub_shaders[i]->name, name ) ) {
			return stub_shaders[i];
		}
	}
	if ( num_stub_shaders == MAX_STUB_SHADERS ) {
		abort();
	}
	sh = calloc( 1, sizeof *sh );
	Q_strncpyz( sh->name, name, sizeof sh->name );
	sh->index = 100 + num_stub_shaders;
	sh->defaultShader = strstr( name, "missing" ) != NULL;
	stub_shaders[num_stub_shaders++] = sh;
	return sh;
}

/* ---- setup -------------------------------------------------------------- */

void m_files( int n, const char **names, const byte **data, const int *lens ) {
	fs_count = n;
	fs_names = names;
	fs_data = data;
	fs_lens = lens;
}

static bmodel_t brush_bounds = { { { -1, -2, -3 }, { 4, 5, 6 } }, NULL, 0 };

/* Before each run: an empty renderer, and the model table made by the side
   run (R_ModelInit). */
void m_reset( int ref ) {
	ri.Error = stub_Error;
	ri.Printf = stub_Printf;
	ri.Hunk_Alloc = stub_Hunk_Alloc;
	ri.FS_ReadFile = stub_FS_ReadFile;
	ri.FS_FreeFile = stub_FS_FreeFile;

	if ( hunk ) {
		memset( hunk, 0, hunk_used );
	}
	hunk_used = 0;
	hunk_blocks = 0;
	memset( &tr, 0, sizeof tr );
	log_text.len = 0;
	if ( log_text.buf ) log_text.buf[0] = 0;
	files_out = 0;

	if ( ref ) ref_R_ModelInit(); else R_ModelInit();
}

const char *m_log( void ) {
	logf_( "%s", "" );
	return log_text.buf;
}

int m_files_out( void ) {
	return files_out;
}

/* ---- running one operation ---------------------------------------------- */

enum { OP_REGISTER, OP_LERP, OP_BOUNDS, OP_LIST, OP_BRUSH, OP_FILL, OP_BEGIN };

static unsigned fbits( float f ) {
	unsigned u;
	memcpy( &u, &f, 4 );
	return u;
}

/* Fills the stack below with a pattern, so that tr_model.c reading a
   variable it never set reads the same, non-zero, every time. */
static void __attribute__((noinline)) poison_stack( void ) {
	volatile byte junk[65536];
	int k;
	for ( k = 0; k < (int)sizeof junk; k++ ) {
		junk[k] = (byte)( 0xa5 ^ k );
	}
}

/* Runs op on the reference (ref) or the port, logging what it returned;
   returns -999999 if it dropped (ri.Error). */
int m_call( int ref, int op, const char *a, int i, int j, int k, float f ) {
	volatile int ret = 0;

	logf_( "op %d %s %d %d %d %08x\n", op, a ? a : "-", i, j, k, fbits( f ) );
	poison_stack();
	m_jmp_armed = 1;
	if ( setjmp( m_jmp ) ) {
		m_jmp_armed = 0;
		logf_( "-> dropped\n" );
		return -999999;
	}
	switch ( op ) {
	case OP_REGISTER:
		ret = ref ? ref_RE_RegisterModel( a ) : RE_RegisterModel( a );
		break;
	case OP_LERP: {
		orientation_t o;
		int n;
		memset( &o, 0x55, sizeof o );
		ret = ref ? ref_R_LerpTag( &o, i, j, k, f, a ) : R_LerpTag( &o, i, j, k, f, a );
		logf_( "tag" );
		for ( n = 0; n < 12; n++ ) {
			logf_( " %08x", fbits( ( (float *)&o )[n] ) );
		}
		logf_( "\n" );
		break;
	}
	case OP_BOUNDS: {
		vec3_t mins, maxs;
		memset( mins, 0x55, sizeof mins );
		memset( maxs, 0x55, sizeof maxs );
		if ( ref ) ref_R_ModelBounds( i, mins, maxs ); else R_ModelBounds( i, mins, maxs );
		logf_( "bounds %08x %08x %08x %08x %08x %08x\n", fbits( mins[0] ), fbits( mins[1] ), fbits( mins[2] ),
			fbits( maxs[0] ), fbits( maxs[1] ), fbits( maxs[2] ) );
		break;
	}
	case OP_LIST:
		if ( ref ) {
			/* The port keeps no data for a model that failed, where
			   tr_model.c kept the levels it had loaded (and counted them
			   in the list): the same here. */
			int n;
			for ( n = 1; n < tr.numModels; n++ ) {
				if ( tr.models[n]->type == MOD_BAD ) {
					memset( tr.models[n]->md3, 0, sizeof( tr.models[n]->md3 ) );
				}
			}
			ref_R_Modellist_f();
		} else {
			R_Modellist_f();
		}
		break;
	case OP_BEGIN: {
		glconfig_t out;
		memset( &out, 0x55, sizeof out );
		memset( &glConfig, 0x11, sizeof glConfig );
		tr.registered = qfalse;
		tr.viewCluster = 5;
		if ( ref ) ref_RE_BeginRegistration( &out ); else RE_BeginRegistration( &out );
		logf_( "config %d, viewCluster %d, registered %d\n", !memcmp( &out, &glConfig, sizeof out ), tr.viewCluster, tr.registered );
		break;
	}
	case OP_BRUSH: {
		/* a brush model, as the world loader makes */
		model_t *m = ref ? ref_R_AllocModel() : R_AllocModel();
		if ( m ) {
			m->type = MOD_BRUSH;
			m->bmodel = &brush_bounds;
			Com_sprintf( m->name, sizeof m->name, "*%d", i );
			ret = m->index;
		} else {
			ret = -1;
		}
		break;
	}
	case OP_FILL:
		/* the table full */
		while ( tr.numModels < MAX_MOD_KNOWN ) {
			model_t *m = ref ? ref_R_AllocModel() : R_AllocModel();
			Com_sprintf( m->name, sizeof m->name, "*fill%d", m->index );
			m->type = MOD_BRUSH;
			m->bmodel = &brush_bounds;
		}
		break;
	}
	m_jmp_armed = 0;
	logf_( "-> %d\n", ret );
	return ret;
}

/* ---- the dump ----------------------------------------------------------- */

#define D( ... ) tprintf( &dump_text, __VA_ARGS__ )

static uint64_t hash_bytes( const byte *p, size_t n ) {
	uint64_t h = 14695981039346656037ull;
	size_t i;
	for ( i = 0; i < n; i++ ) {
		h = ( h ^ p[i] ) * 1099511628211ull;
	}
	return h;
}

/* Whether the reference left a model the renderer can draw: every level up
   to numLods has data with frames, and no fewer than the first level's.
   (Where tr_model.c did not, the port does something else.) */
int m_drawable( void ) {
	int i, k;
	for ( i = 1; i < tr.numModels; i++ ) {
		model_t *m = tr.models[i];
		if ( m->type != MOD_MESH ) {
			continue;
		}
		if ( m->numLods < 1 || m->numLods > MD3_MAX_LODS ) {
			return 0;
		}
		for ( k = 0; k < m->numLods; k++ ) {
			if ( !m->md3[k] || m->md3[k]->numFrames < 1 || m->md3[k]->numFrames < m->md3[0]->numFrames ) {
				return 0;
			}
		}
	}
	return 1;
}

/* The model table in text (valid until the next dump). */
const char *m_dump( void ) {
	int i, k, l;

	dump_text.len = 0;
	D( "models %d\n", tr.numModels );
	for ( i = 0; i < tr.numModels; i++ ) {
		model_t *m = tr.models[i];
		D( "model %d %s type %d index %d size %d", i, m->name, m->type, m->index, m->dataSize );
		if ( m->type == MOD_BAD ) {
			/* (what tr_model.c left of a model that failed is not used) */
			D( "\n" );
			continue;
		}
		D( " bmodel %d lods %d md4 %d", m->bmodel != NULL, m->numLods, m->md4 != NULL );
		for ( k = 0; k < MD3_MAX_LODS; k++ ) {
			md3Header_t *h = m->md3[k];
			if ( !h ) {
				D( " [-]" );
				continue;
			}
			for ( l = 0; l < k && m->md3[l] != h; l++ ) {
			}
			if ( l < k ) {
				D( " [=%d]", l );
				continue;
			}
			D( " [frames %d tags %d surfaces %d end %d hash %016llx]", h->numFrames, h->numTags, h->numSurfaces,
				h->ofsEnd, (unsigned long long)hash_bytes( (byte *)h, h->ofsEnd ) );
		}
		D( "\n" );
	}
	return dump_text.buf;
}

/* ---- for the invariant check -------------------------------------------- */

int m_num_models( void ) {
	return tr.numModels;
}

model_t *m_model( int i ) {
	return tr.models[i];
}

/* ---- layout ------------------------------------------------------------- */

const int m_layout[] = {
	sizeof( model_t ), offsetof( model_t, type ), offsetof( model_t, index ), offsetof( model_t, dataSize ),
	offsetof( model_t, bmodel ), offsetof( model_t, md3 ), offsetof( model_t, md4 ), offsetof( model_t, numLods ),
	sizeof( md3Header_t ), offsetof( md3Header_t, numFrames ), offsetof( md3Header_t, ofsEnd ),
	sizeof( md3Surface_t ), offsetof( md3Surface_t, numFrames ), offsetof( md3Surface_t, ofsXyzNormals ), offsetof( md3Surface_t, ofsEnd ),
	sizeof( md3Tag_t ), offsetof( md3Tag_t, origin ), sizeof( md3Frame_t ), offsetof( md3Frame_t, radius ),
	sizeof( md3Shader_t ), sizeof( bmodel_t ), sizeof( orientation_t ), offsetof( orientation_t, axis ),
	/* constants */
	MAX_MOD_KNOWN, MD3_MAX_LODS, SF_MD3, MOD_BAD, MOD_BRUSH, MOD_MESH, MOD_MD4, SHADER_MAX_VERTEXES, SHADER_MAX_INDEXES,
	MD3_IDENT, MD4_IDENT, MD3_VERSION,
};
const int m_layout_len = sizeof( m_layout ) / sizeof( m_layout[0] );
