/* The reference of src/render/marks_test.zig: the original
 * code/renderer/tr_marks.c and tr_noise.c (what they export renamed ref_*;
 * the faults of tr_marks.c are fixed there), on the same tr and map as the
 * port. */
#include <stdio.h>
#include <stdlib.h>
#include "../code/renderer/tr_local.h"

#define R_BoxSurfaces_r ref_R_BoxSurfaces_r
#define R_AddMarkFragments ref_R_AddMarkFragments
#define R_MarkFragments ref_R_MarkFragments
#define R_NoiseInit ref_R_NoiseInit
#define R_NoiseGet4f ref_R_NoiseGet4f
#include "../code/renderer/tr_marks.c"
#include "../code/renderer/tr_noise.c"

trGlobals_t tr;

int ref_chop( int n, vec3_t *in, vec3_t *out, vec3_t normal, float dist ) {
	int num = 0;
	R_ChopPolyBehindPlane( n, in, &num, out, normal, dist, 0.5 );
	return num;
}

void QDECL Com_Error( int level, const char *fmt, ... ) {
	(void)level;
	fprintf( stderr, "unexpected Com_Error: %s\n", fmt );
	abort();
}
void QDECL Com_Printf( const char *fmt, ... ) {
	(void)fmt;
}
