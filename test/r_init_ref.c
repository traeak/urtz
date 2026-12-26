/* The reference and the stubs of src/render/init_test.zig: the original
 * code/renderer/tr_init.c (its globals renamed ref_*; its faults are fixed
 * there), and what it, src/render/init.zig and screenshot.zig need of the
 * renderer and the client. */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "r_init_ref_names.h"
#ifndef TR_INIT
#define TR_INIT "../code/renderer/tr_init.c"
#endif
#include TR_INIT

trGlobals_t		tr;
backEndState_t	backEnd;
shaderCommands_t	tess;
refimport_t		ri;
rhiApi_t		rhi;
backEndData_t	*backEndData[SMP_FRAMES];

/* the glConfig of the side that runs */
glconfig_t *i_gl;

/* ---- what happened -------------------------------------------------------- */

static char log_buf[1 << 20];
static size_t log_len;
static void logf_( const char *fmt, ... ) {
	va_list ap;
	int n;
	va_start( ap, fmt );
	n = vsnprintf( log_buf + log_len, sizeof log_buf - log_len, fmt, ap );
	va_end( ap );
	if ( n < 0 || (size_t)n >= sizeof log_buf - log_len ) {
		fprintf( stderr, "the log is full\n" );
		abort();
	}
	log_len += n;
}
const char *i_log( void ) { return log_buf; }

static unsigned hash( const void *data, int size ) {
	const byte *p = data;
	unsigned h = 2166136261u;
	while ( size-- > 0 ) {
		h = ( h ^ *p++ ) * 16777619u;
	}
	return h;
}

static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char msg[9000];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( msg, sizeof msg, fmt, ap );
	va_end( ap );
	logf_( "print %d %s", level, msg );
}
static void QDECL stub_Error( int level, const char *fmt, ... ) {
	(void)level;
	fprintf( stderr, "unexpected Error: %s\n", fmt );
	abort();
}
void QDECL Com_Error( int level, const char *fmt, ... ) { stub_Error( level, "%s", fmt ); }
void QDECL Com_Printf( const char *fmt, ... ) { logf_( "Com_Printf %s", fmt ); }

/* ---- cvars ---------------------------------------------------------------- */

#define CVARS 128
static cvar_t cv[CVARS];
static char cv_name[CVARS][64], cv_text[CVARS][64];
static int cv_num;
static struct { char name[64], text[64]; } user[16];
static int user_num;

static void setCvar( cvar_t *v, const char *text ) {
	snprintf( v->string, 64, "%s", text );
	v->value = atof( text );
	v->integer = atoi( text );
	v->modified = qtrue;
}
static cvar_t *findCvar( const char *name ) {
	int i;
	for ( i = 0; i < cv_num; i++ ) {
		if ( !strcmp( cv_name[i], name ) ) {
			return &cv[i];
		}
	}
	if ( cv_num == CVARS ) {
		abort();
	}
	snprintf( cv_name[cv_num], 64, "%s", name );
	cv[cv_num].name = cv_name[cv_num];
	cv[cv_num].string = cv_text[cv_num];
	return &cv[cv_num++];
}
/* the same cvar for a name each time, with the user's value or the default */
static cvar_t *stub_Cvar_Get( const char *name, const char *value, int flags ) {
	cvar_t *v = findCvar( name );
	int i;
	logf_( "get %s '%s' %d\n", name, value, flags );
	setCvar( v, value );
	for ( i = 0; i < user_num; i++ ) {
		if ( !strcmp( user[i].name, name ) ) {
			setCvar( v, user[i].text );
		}
	}
	return v;
}
static void stub_Cvar_Set( const char *name, const char *value ) {
	logf_( "set %s '%s'\n", name, value );
	setCvar( findCvar( name ), value );
}
void i_user( const char *name, const char *text ) {
	snprintf( user[user_num].name, 64, "%s", name );
	snprintf( user[user_num++].text, 64, "%s", text );
}

/* ---- commands ------------------------------------------------------------- */

static struct { char name[32]; void (*run)( void ); } cmds[32];
static int cmd_num;
static char args[2][400];
static int arg_num;

static void stub_AddCommand( const char *name, void (*run)( void ) ) {
	logf_( "add %s\n", name );
	snprintf( cmds[cmd_num].name, 32, "%s", name );
	cmds[cmd_num++].run = run;
}
static void stub_RemoveCommand( const char *name ) {
	int i, n = 0;
	for ( i = 0; i < cmd_num; i++ ) {
		if ( !strcmp( cmds[i].name, name ) ) {
			cmds[i--] = cmds[--cmd_num];
			n++;
		}
	}
	logf_( "remove %s: %d, %d left\n", name, n, cmd_num );
}
static int stub_Argc( void ) { return arg_num; }
static char *stub_Argv( int i ) { return i < arg_num && i < 2 ? args[i] : ""; }
/* argc may be more than the two that are there */
void i_exec( const char *name, const char *arg, int argc ) {
	int i;
	snprintf( args[0], sizeof args[0], "%s", name );
	snprintf( args[1], sizeof args[1], "%s", arg );
	arg_num = argc;
	logf_( "] %s %s (%d)\n", name, arg, argc );
	for ( i = 0; i < cmd_num; i++ ) {
		if ( !strcmp( cmds[i].name, name ) ) {
			cmds[i].run();
			return;
		}
	}
	logf_( "unknown command\n" );
}

/* ---- memory, with guards --------------------------------------------------- */

#define GUARD 64
static struct { byte *p; int size; } temp[8];
static int temp_num;
static void *stub_AllocateTemp( int size ) {
	byte *p;
	if ( size <= 0 || temp_num == 8 ) {
		fprintf( stderr, "temp memory of %d\n", size );
		abort();
	}
	p = malloc( size + 2 * GUARD );
	memset( p, 0xA5, size + 2 * GUARD );
	temp[temp_num].p = p + GUARD;
	temp[temp_num++].size = size;
	return p + GUARD;
}
static void stub_FreeTemp( void *block ) {
	int i, size;
	byte *p = block;
	if ( !temp_num || temp[temp_num - 1].p != p ) {
		fprintf( stderr, "temp memory isn't freed in turn\n" );
		abort();
	}
	size = temp[--temp_num].size;
	for ( i = 0; i < GUARD; i++ ) {
		if ( p[-1 - i] != 0xA5 || p[size + i] != 0xA5 ) {
			fprintf( stderr, "written outside of the temp memory\n" );
			abort();
		}
	}
	free( p - GUARD );
}
static byte *hunk[4];
static int hunk_num;
static void *stub_HunkAlloc( int size, ha_pref pref ) {
	logf_( "hunk %d %d\n", size, pref );
	if ( size <= 0 || hunk_num == 4 ) {
		abort();
	}
	return hunk[hunk_num++] = calloc( 1, size );
}

/* ---- files ----------------------------------------------------------------- */

int i_free; /* the first screenshot number that isn't there */
static void stub_WriteFile( const char *name, const void *data, int size ) {
	logf_( "file %s %d %08x\n", name, size, hash( data, size ) );
}
static qboolean stub_FileExists( const char *name ) {
	int n = -1;
	if ( sscanf( name, "screenshots/shot%d", &n ) != 1 || n % 500 == 0 ) {
		logf_( "exists %s\n", name );
	}
	return n < i_free;
}
void SaveJPG( char *name, int quality, int w, int h, unsigned char *pixels ) {
	logf_( "jpg %s %d %d %d %08x\n", name, quality, w, h, hash( pixels, w * h * 4 ) );
}
int SaveJPGToBuffer( byte *to, int quality, int w, int h, byte *pixels ) {
	unsigned n = hash( pixels, w * h * 4 );
	logf_( "jpg %d %d %d\n", quality, w, h );
	memcpy( to, &n, 4 );
	return 4;
}
static void stub_WriteVideo( const byte *data, int size ) {
	logf_( "video %d %08x\n", size, hash( data, size ) );
}

/* ---- the screen ------------------------------------------------------------- */

/* as src/render/gpu.zig does it: rows of three bytes a pixel are padded, and
 * the padding isn't written */
static void stub_ReadPixels( int x, int y, int w, int h, int comps, byte *out ) {
	int row = ( w * comps + 3 ) & ~3, i, j, k;
	unsigned r = x * 31 + y * 17 + 12345;
	logf_( "read %d %d %d %d %d\n", x, y, w, h, comps );
	for ( j = 0; j < h; j++ ) {
		for ( i = 0; i < w; i++ ) {
			for ( k = 0; k < comps; k++ ) {
				r = r * 1103515245u + 12345;
				out[j * row + i * comps + k] = r >> 16;
			}
		}
	}
}
void R_GammaCorrect( byte *p, int size ) {
	logf_( "gamma %d\n", size );
	while ( size-- > 0 ) {
		*p = 255 - ( *p >> 1 );
		p++;
	}
}

/* a frame's commands: the first at an odd address */
byte i_queue[4096];
int i_used, i_room;
void *R_GetCommandBuffer( int bytes ) {
	void *p = i_queue + 1 + i_used;
	logf_( "command %d\n", bytes );
	if ( i_used + bytes > i_room ) {
		return NULL;
	}
	i_used += bytes;
	return p;
}

/* ---- the rest ---------------------------------------------------------------- */

#define SAYS( name ) void name( void ) { logf_( #name "\n" ); }
SAYS( R_ImageList_f ) SAYS( R_ShaderList_f ) SAYS( R_SkinList_f ) SAYS( R_Modellist_f )
SAYS( R_NoiseInit ) SAYS( R_InitImages ) SAYS( R_InitShaders ) SAYS( R_InitSkins )
SAYS( R_ModelInit ) SAYS( R_InitFreeType ) SAYS( R_DoneFreeType ) SAYS( RHI_PrintStats )
SAYS( R_ShutdownCommandBuffers ) SAYS( R_DeleteTextures )
void R_InitFogTable( void ) { logf_( "R_InitFogTable %08x\n", hash( tr.sinTable, sizeof tr.sinTable ) ); }
void R_SyncRenderThread( void ) { logf_( "R_SyncRenderThread %d\n", tr.registered ); }
void R_ToggleSmpFrame( void ) { logf_( "R_ToggleSmpFrame %d\n", backEndData[1] != NULL ); }
void R_InitCommandBuffers( void ) { logf_( "R_InitCommandBuffers\n" ); }
void RHI_InitGPU( void ) { logf_( "RHI_InitGPU %d\n", i_gl->vidWidth ); }
int UrtGpu_MaxTextureSize( void ) { return 16384; }
void GLimp_Init( void ) { logf_( "GLimp_Init\n" ); i_gl->vidWidth = 37; i_gl->vidHeight = 21; }
void R_FindSun( void ) { logf_( "R_FindSun\n" ); }
void R_PrepareDraws( void ) { logf_( "R_PrepareDraws\n" ); }
void R_PrepareModels( void ) { logf_( "R_PrepareModels\n" ); }
void UrtGpu_KeepAlpha( int keep ) { logf_( "UrtGpu_KeepAlpha %d\n", keep ); }
void GLimp_Shutdown( void ) { logf_( "GLimp_Shutdown %d\n", tr.registered ); memset( i_gl, 0, sizeof *i_gl ); }

/* in the client's table: only where they point is compared */
#define NEVER { abort(); }
void RE_BeginRegistration( glconfig_t *a ) NEVER
qhandle_t RE_RegisterModel( const char *a ) NEVER
qhandle_t RE_RegisterSkin( const char *a ) NEVER
qhandle_t RE_RegisterShader( const char *a ) NEVER
qhandle_t RE_RegisterShaderNoMip( const char *a ) NEVER
void RE_LoadWorldMap( const char *a ) NEVER
void RE_SetWorldVisData( const byte *a ) NEVER
void RE_BeginFrame( stereoFrame_t a ) NEVER
void RE_EndFrame( int *a, int *b ) NEVER
int R_MarkFragments( int a, const vec3_t *b, const vec3_t c, int d, vec3_t e, int f, markFragment_t *g ) NEVER
int R_LerpTag( orientation_t *a, qhandle_t b, int c, int d, float e, const char *f ) NEVER
void R_ModelBounds( qhandle_t a, vec3_t b, vec3_t c ) NEVER
void RE_ClearScene( void ) NEVER
void RE_AddRefEntityToScene( const refEntity_t *a ) NEVER
void RE_AddPolyToScene( qhandle_t a, int b, const polyVert_t *c, int d ) NEVER
int R_LightForPoint( vec3_t a, vec3_t b, vec3_t c, vec3_t d ) NEVER
void RE_AddLightToScene( const vec3_t a, float b, float c, float d, float e ) NEVER
void RE_AddAdditiveLightToScene( const vec3_t a, float b, float c, float d, float e ) NEVER
void RE_RenderScene( const refdef_t *a ) NEVER
void RE_SetColor( const float *a ) NEVER
void RE_StretchPic( float a, float b, float c, float d, float e, float f, float g, float h, qhandle_t i ) NEVER
void RE_StretchRaw( int a, int b, int c, int d, int e, int f, const byte *g, int h, qboolean i ) NEVER
void RE_UploadCinematic( int a, int b, int c, int d, const byte *e, int f, qboolean g ) NEVER
void RE_RegisterFont( const char *a, int b, fontInfo_t *c ) NEVER
void R_RemapShader( const char *a, const char *b, const char *c ) NEVER
qboolean R_GetEntityToken( char *a, int b ) NEVER
qboolean R_inPVS( const vec3_t a, const vec3_t b ) NEVER
void RE_TakeVideoFrame( int a, int b, byte *c, byte *d, qboolean e ) NEVER
void RE_DrawArc( const float *a, const float *b, float c, float d, float e, qhandle_t f ) NEVER
void RE_DrawGlow( const float *a, qhandle_t b ) NEVER
void RE_DrawArrow( const float *a, qhandle_t b ) NEVER

/* ---- a game ------------------------------------------------------------------ */

void i_reset( refimport_t *client ) {
	log_len = 0;
	log_buf[0] = 0;
	cmd_num = user_num = temp_num = 0;
	i_used = 0;
	i_room = sizeof i_queue - 1;
	memset( i_queue, 0x5A, sizeof i_queue );
	while ( hunk_num ) {
		free( hunk[--hunk_num] );
	}
	backEndData[0] = backEndData[1] = NULL;
	memset( &tr, 0x77, sizeof tr );
	tr.registered = qfalse;
	tr.world = NULL;
	memset( &backEnd, 0x77, sizeof backEnd );
	memset( &tess, 0x77, sizeof tess );
	memset( &ri, 0, sizeof ri );
	memset( &rhi, 0, sizeof rhi );
	rhi.ReadPixels = stub_ReadPixels;
	memset( client, 0, sizeof *client );
	client->Printf = stub_Printf;
	client->Error = stub_Error;
	client->Hunk_Alloc = stub_HunkAlloc;
	client->Hunk_AllocateTempMemory = stub_AllocateTemp;
	client->Hunk_FreeTempMemory = stub_FreeTemp;
	client->Cvar_Get = stub_Cvar_Get;
	client->Cvar_Set = stub_Cvar_Set;
	client->Cmd_AddCommand = stub_AddCommand;
	client->Cmd_RemoveCommand = stub_RemoveCommand;
	client->Cmd_Argc = stub_Argc;
	client->Cmd_Argv = stub_Argv;
	client->FS_WriteFile = stub_WriteFile;
	client->FS_FileExists = stub_FileExists;
	client->CL_WriteAVIVideoFrame = stub_WriteVideo;
}
