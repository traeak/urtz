/* The reference and the stubs of src/render/scene_test.zig: the original
 * code/renderer/tr_scene.c and tr_cmds.c (what they export renamed ref_*;
 * faults fixed there: room for the end of a full frame, a list that always
 * ends, polygons without corners), and what they and src/render/scene.zig and
 * commands.zig need of the renderer.  Each side has counters of its own, so the
 * test runs whole frames on one and then on the other; what the stubs are
 * given, with all it points to, goes to a log. */
#include <setjmp.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include "../code/renderer/tr_local.h"

#define r_firstSceneDrawSurf ref_r_firstSceneDrawSurf
#define r_numdlights ref_r_numdlights
#define r_firstSceneDlight ref_r_firstSceneDlight
#define r_numentities ref_r_numentities
#define r_firstSceneEntity ref_r_firstSceneEntity
#define r_numpolys ref_r_numpolys
#define r_firstScenePoly ref_r_firstScenePoly
#define r_numpolyverts ref_r_numpolyverts
#define R_ToggleSmpFrame ref_R_ToggleSmpFrame
#define RE_ClearScene ref_RE_ClearScene
#define R_AddPolygonSurfaces ref_R_AddPolygonSurfaces
#define RE_AddPolyToScene ref_RE_AddPolyToScene
#define RE_AddRefEntityToScene ref_RE_AddRefEntityToScene
#define RE_AddDynamicLightToScene ref_RE_AddDynamicLightToScene
#define RE_AddLightToScene ref_RE_AddLightToScene
#define RE_AddAdditiveLightToScene ref_RE_AddAdditiveLightToScene
#define RE_RenderScene ref_RE_RenderScene
#define renderCommandList ref_renderCommandList
#define renderThreadActive ref_renderThreadActive
#define c_blockedOnRender ref_c_blockedOnRender
#define c_blockedOnMain ref_c_blockedOnMain
#define R_PerformanceCounters ref_R_PerformanceCounters
#define R_InitCommandBuffers ref_R_InitCommandBuffers
#define R_ShutdownCommandBuffers ref_R_ShutdownCommandBuffers
#define R_IssueRenderCommands ref_R_IssueRenderCommands
#define R_SyncRenderThread ref_R_SyncRenderThread
#define R_GetCommandBuffer ref_R_GetCommandBuffer
#define R_AddDrawSurfCmd ref_R_AddDrawSurfCmd
#define RE_SetColor ref_RE_SetColor
#define RE_StretchPic ref_RE_StretchPic
#define RE_BeginFrame ref_RE_BeginFrame
#define RE_EndFrame ref_RE_EndFrame
#define RE_TakeVideoFrame ref_RE_TakeVideoFrame
#include "../code/renderer/tr_scene.c"
#include "../code/renderer/tr_cmds.c"
#undef R_AddPolygonSurfaces
#undef R_AddDrawSurfCmd
#undef renderThreadActive

trGlobals_t		tr;
refimport_t		ri;
glconfig_t		glConfig;
backEndState_t	backEnd;
int				max_polys, max_polyverts;
backEndData_t	*backEndData[SMP_FRAMES];
int				u_ref;

#define U_POLYS 700
#define U_VERTS 3200
static struct { backEndData_t d; srfPoly_t polys[U_POLYS]; polyVert_t verts[U_VERTS]; } buffers[SMP_FRAMES];

static cvar_t cvars[11];
cvar_t *r_smp = &cvars[0], *r_norefresh = &cvars[1], *r_dynamiclight = &cvars[2], *r_vertexLight = &cvars[3], *r_speeds = &cvars[4],
	*r_showSmp = &cvars[5], *r_skipBackEnd = &cvars[6], *r_textureMode = &cvars[7], *r_gamma = &cvars[8];
void u_cvar( int i, int value, int modified ) { cvars[i].integer = value; cvars[i].modified = modified; cvars[i].string = "GL_LINEAR"; }

static char log_buf[1 << 20];
static size_t log_len;
static int quiet;
static int clock_ms;

static void logf_( const char *fmt, ... ) {
	va_list ap;
	int n;
	if ( quiet || sizeof( log_buf ) - log_len < 4096 ) {
		return;
	}
	va_start( ap, fmt );
	n = vsnprintf( log_buf + log_len, 4096, fmt, ap );
	va_end( ap );
	log_len += n < 4096 ? n : 4095;
}
const char *u_log( size_t *len ) { *len = log_len; return log_buf; }
void u_note( const char *what, int n ) { logf_( "%s %d\n", what, n ); }
void u_quiet( int on ) { quiet = on; }

static unsigned hash( const void *p, size_t size ) {
	const byte *b = p;
	uint32_t h = 2166136261u;
	if ( quiet ) {
		return 0;
	}
	while ( size-- ) {
		h = ( h ^ *b++ ) * 16777619u;
	}
	return h;
}

static jmp_buf drop;
static void QDECL stub_Printf( int level, const char *fmt, ... ) {
	char text[2048];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( text, sizeof( text ), fmt, ap );
	va_end( ap );
	logf_( "print %d: %s\n", level, text );
}
static void QDECL stub_Error( int level, const char *fmt, ... ) {
	char text[2048];
	va_list ap;
	va_start( ap, fmt );
	vsnprintf( text, sizeof( text ), fmt, ap );
	va_end( ap );
	logf_( "error %d: %s\n", level, text );
	longjmp( drop, 1 );
}
static int stub_Milliseconds( void ) { return clock_ms += 7; }
void QDECL Com_Error( int level, const char *fmt, ... ) { (void)level; (void)fmt; logf_( "Com_Error\n" ); longjmp( drop, 1 ); }
void QDECL Com_Printf( const char *fmt, ... ) { (void)fmt; logf_( "Com_Printf\n" ); }

int u_run( void (*f)( void * ), void *arg ) {
	if ( setjmp( drop ) ) {
		return 1;
	}
	f( arg );
	return 0;
}

/* a side starts: what both share is as it was for the other */
void u_start( int ref ) {
	int i;
	u_ref = ref;
	log_len = 0;
	clock_ms = 0;
	memset( &tr, 0, sizeof( tr ) );
	memset( &backEnd, 0, sizeof( backEnd ) );
	memset( &glConfig, 0, sizeof( glConfig ) );
	for ( i = 0; i < SMP_FRAMES; i++ ) {
		/* (the surfaces are not theirs) */
		memset( (byte *)&buffers[i] + offsetof( backEndData_t, dlights ), 0x55, sizeof( buffers[i] ) - offsetof( backEndData_t, dlights ) );
		backEndData[i] = &buffers[i].d;
		backEndData[i]->polys = buffers[i].polys;
		backEndData[i]->polyVerts = buffers[i].verts;
	}
	ri.Printf = stub_Printf;
	ri.Error = stub_Error;
	ri.Milliseconds = stub_Milliseconds;
}
void u_thread_active( int on ) { renderThreadActive = on; ref_renderThreadActive = on; }

static size_t command_size( int id ) {
	switch ( id ) {
	case RC_SET_COLOR: return sizeof( setColorCommand_t );
	case RC_STRETCH_PIC: return sizeof( stretchPicCommand_t );
	case RC_DRAW_SURFS: return sizeof( drawSurfsCommand_t );
	case RC_DRAW_BUFFER: return sizeof( drawBufferCommand_t );
	case RC_SWAP_BUFFERS: return sizeof( swapBuffersCommand_t );
	case RC_SCREENSHOT: return sizeof( screenshotCommand_t );
	case RC_VIDEOFRAME: return sizeof( videoFrameCommand_t );
	default: return 0;
	}
}

/* the list as it is read: all of it, with the gaps in the commands.  The
 * number of commands; -1 if it isn't as long as it says */
static int log_list( const renderCommandList_t *list, int used ) {
	const byte *p = list->cmds;
	int n = 0, id;
	size_t size;
	for ( ;; ) {
		memcpy( &id, p, 4 );
		size = command_size( id );
		if ( !size ) {
			break;
		}
		if ( id != RC_STRETCH_PIC && id != RC_SET_COLOR ) {
			logf_( "command %d at %d\n", id, (int)( p - list->cmds ) );
		}
		p += size;
		n++;
	}
	logf_( "list %d commands, %d bytes %x\n", n, (int)( p - list->cmds ), hash( list->cmds, p - list->cmds + 4 ) );
	return id == RC_END_OF_LIST && ( used < 0 || used == p - list->cmds ) ? n : -1;
}
/* of the frame that is being made */
int u_list( void ) {
	const renderCommandList_t *list = &backEndData[tr.smpFrame]->commands;
	return log_list( list, list->used );
}
void u_state( void ) {
	logf_( "tr %x backEnd %x glConfig %x\n", hash( &tr, offsetof( trGlobals_t, models ) ), hash( &backEnd, sizeof( backEnd ) ), hash( &glConfig, sizeof( glConfig ) ) );
}

void RB_ExecuteRenderCommands( const void *data ) {
	int i, *counts = (int *)&backEnd.pc;
	const renderCommandList_t *list = (const void *)( (const byte *)data - offsetof( renderCommandList_t, cmds ) );
	logf_( "execute buffer %d, %d used\n", list == &backEndData[1]->commands, list->used );
	if ( !quiet && log_list( list, -1 ) < 0 ) {
		logf_( "no end\n" );
	}
	for ( i = 0; i < (int)( sizeof( backEnd.pc ) / sizeof( int ) ); i++ ) {
		counts[i] = 100 + i * 7 + list->cmds[4];
	}
	backEnd.pc.msec = stub_Milliseconds();
}
void RB_RenderThread( void ) {}
int u_spawn;
qboolean GLimp_SpawnRenderThread( void (*f)( void ) ) { logf_( "spawn %d\n", f == RB_RenderThread ); return u_spawn; }
void GLimp_FrontEndSleep( void ) { logf_( "sleep\n" ); }
void GLimp_WakeRenderer( void *data ) {
	logf_( "wake %d\n", data == NULL );
	if ( data ) {
		log_list( data, -1 );
	}
}
int R_SumOfUsedImages( void ) { return 123456789; }
void R_TextureMode( const char *s ) { logf_( "texture mode %s, modified %d\n", s, r_textureMode->modified ); }
void R_SetColorMappings( void ) { logf_( "colors, modified %d\n", r_gamma->modified ); }

static shader_t shaders[8];
shader_t *R_GetShaderByHandle( qhandle_t h ) { logf_( "shader %d\n", h ); return &shaders[h & 7]; }
void R_AddDrawSurf( surfaceType_t *surface, shader_t *shader, int fogIndex, int dlightMap ) {
	logf_( "add %d %p %d fog %d light %d entity %d\n", *surface, (void *)surface, (int)( shader - shaders ), fogIndex, dlightMap, tr.shiftedEntityNum );
	tr.refdef.numDrawSurfs++;
}

/* all that the scene has */
void R_RenderView( viewParms_t *parms ) {
	const trRefdef_t *r = &tr.refdef;
	int i, first = r->numDrawSurfs, num = ( tr.sceneCount * 37 ) % 900;
	logf_( "view %x of refdef %x scene %d: %d entities %p %x, %d lights %p %x, %d polys %p %x\n", hash( parms, sizeof( *parms ) ), hash( r, sizeof( *r ) ),
		tr.frameSceneNum, r->num_entities, (void *)r->entities, hash( r->entities, r->num_entities * sizeof( *r->entities ) ),
		r->num_dlights, (void *)r->dlights, hash( r->dlights, r->num_dlights * sizeof( *r->dlights ) ),
		r->numPolys, (void *)r->polys, hash( r->polys, r->numPolys * sizeof( *r->polys ) ) );
	for ( i = 0; i < r->numPolys; i++ ) {
		logf_( "poly %p %d fog %d %x\n", (void *)r->polys[i].verts, r->polys[i].numVerts, r->polys[i].fogIndex, hash( r->polys[i].verts, r->polys[i].numVerts * sizeof( polyVert_t ) ) );
	}
	tr.viewParms = *parms;
	tr.viewParms.zFar = 1234.5f + tr.sceneCount;
	if ( u_ref ) {
		ref_R_AddPolygonSurfaces();
	} else {
		R_AddPolygonSurfaces();
	}
	tr.refdef.numDrawSurfs += num;
	for ( i = 0; i < 10; i++ ) {
		( (int *)&tr.pc )[i] += i + num;
	}
	if ( u_ref ) {
		ref_R_AddDrawSurfCmd( tr.refdef.drawSurfs + first, num );
	} else {
		R_AddDrawSurfCmd( tr.refdef.drawSurfs + first, num );
	}
}

void u_sizes( size_t out[8] ) {
	out[0] = sizeof( trGlobals_t ); out[1] = sizeof( backEndData_t ); out[2] = sizeof( drawSurfsCommand_t ); out[3] = sizeof( stretchPicCommand_t );
	out[4] = sizeof( videoFrameCommand_t ); out[5] = sizeof( refdef_t ); out[6] = sizeof( polyVert_t ); out[7] = sizeof( srfPoly_t );
}
