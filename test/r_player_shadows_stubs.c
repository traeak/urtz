/* What q_shared.c needs, for src/render/player_shadows_test.zig */
#include <stdio.h>
#include <stdlib.h>
#include "../code/qcommon/q_shared.h"

void QDECL Com_Error( int level, const char *fmt, ... ) { (void)level; fprintf( stderr, "Com_Error: %s\n", fmt ); abort(); }
void QDECL Com_Printf( const char *fmt, ... ) { fprintf( stderr, "%s", fmt ); }
